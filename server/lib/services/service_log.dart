import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';

import '../db/cloud_database.dart';
import 'ai_failure.dart';

enum LogCategory {
  service,
  library,
  reading,
  search,
  model,
  tool,
  chat,
  ocr,
  translate,
  tts,
  sync,
  settings,
  backup,
}

/// A local, bounded journal. Never write into a library transaction, its
/// backups or its sync feed. Only fixed categories and known diagnostic codes
/// cross the boundary, including for jobs that outlive the browser.
class ServiceLog {
  ServiceLog(CloudDatabase library, {this.echo = false})
      : _path = p.join(p.dirname(library.dbPath), 'service_log.db'),
        _generation = library.generation;

  static const limit = 300;
  final String _path, _generation;
  final bool echo;
  Database? _store;
  bool _closed = false;

  Database get _db => _store ??= _open();

  Database _open() {
    final db = sqlite3.open(_path);
    try {
      db.execute('''
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        PRAGMA wal_autocheckpoint=32;
        PRAGMA secure_delete=ON;
        CREATE TABLE IF NOT EXISTS settings (
          generation TEXT PRIMARY KEY, enabled INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS entries (
          id INTEGER PRIMARY KEY, at_ms INTEGER NOT NULL, category TEXT NOT NULL,
          status TEXT NOT NULL, duration_ms INTEGER NOT NULL, http_status INTEGER, code TEXT
        );
        CREATE TRIGGER IF NOT EXISTS trim_entries AFTER INSERT ON entries
        BEGIN
          DELETE FROM entries WHERE id <= NEW.id - $limit;
        END;
      ''');
      // A replacement or restored library must not inherit another visit's
      // history, even when reusing the same data directory.
      if (db
              .select('SELECT generation FROM settings')
              .firstOrNull?['generation'] !=
          _generation) {
        db.execute(
            'BEGIN IMMEDIATE; DELETE FROM entries; DELETE FROM settings;');
        db.execute('INSERT INTO settings VALUES (?, 1)', [_generation]);
        db.execute('COMMIT');
      }
      return db;
    } catch (_) {
      db.dispose();
      rethrow;
    }
  }

  void close() {
    _closed = true;
    _store?.dispose();
    _store = null;
  }

  void setEnabled(bool value) =>
      _db.execute('UPDATE settings SET enabled=?', [value ? 1 : 0]);

  void clear() {
    _db.execute('DELETE FROM entries');
    _db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
  }

  Map<String, Object> snapshot() => {
        'enabled':
            _db.select('SELECT enabled FROM settings').single['enabled'] == 1,
        'limit': limit,
        'entries': [
          for (final row in _db
              .select('SELECT * FROM entries ORDER BY id DESC LIMIT $limit'))
            {
              'id': row['id'],
              'atMs': row['at_ms'],
              'category': row['category'],
              'status': row['status'],
              'durationMs': row['duration_ms'],
              if (row['http_status'] != null) 'httpStatus': row['http_status'],
              if (row['code'] != null) 'code': row['code'],
              if (AiFailure.description(row['code']) case final String message)
                'message': message,
            }
        ]
      };

  void record(LogCategory category,
      {required int durationMs,
      String? code,
      int? httpStatus,
      bool cancelled = false}) {
    if (_closed) return;
    final known = AiFailure.description(code) != null ? code : null;
    final failed = code != null || (httpStatus ?? 0) >= 400;
    final status = cancelled
        ? 'cancelled'
        : failed
            ? 'error'
            : 'ok';
    // A probe may return 424 even when the upstream rejected it with 404.
    // Prefer a precise known upstream status over the wrapper status.
    final upstream = known == null ? null : int.tryParse(known.split('_').last);
    final http = upstream ?? httpStatus;
    try {
      _db.execute('''
        INSERT INTO entries(at_ms, category, status, duration_ms, http_status, code)
        SELECT ?,?,?,?,?,? FROM settings WHERE enabled=1 AND generation=?
      ''', [
        DateTime.now().millisecondsSinceEpoch,
        category.name,
        status,
        durationMs,
        http != null && http >= 100 && http <= 599 ? http : null,
        known ?? (code != null ? 'failed' : null),
        _generation,
      ]);
      if (echo && _db.updatedRows == 1) {
        stdout.writeln('${category.name} $status ${durationMs}ms');
      }
    } on SqliteException {
      // Unavailable diagnostic storage must not break reading or AI jobs.
    } on IOException {
      // The optional console may also have been closed.
    }
  }

  Future<Response> observe(Request req, Handler handler) async {
    final path = req.url.path;
    if (path == 'api/admin/logs' || path == 'api/events') return handler(req);
    final watch = Stopwatch()..start();
    final Response response;
    try {
      response = await handler(req);
    } catch (_) {
      record(_category(path),
          durationMs: watch.elapsedMilliseconds, httpStatus: 500);
      rethrow;
    }
    // Suppress background polling, file chunks and progress ticks. The SSE
    // handshake is not a successful reply: the producer records completion.
    if (response.statusCode >= 400 ||
        path == 'api/books' ||
        path == 'api/search' ||
        (req.method != 'GET' &&
            req.method != 'HEAD' &&
            !const {'api/web/state', 'api/ai/chat/stream', 'api/ai/turns/read'}
                .contains(path) &&
            !path.endsWith('/reading-time') &&
            !path.endsWith('/progress') &&
            !path.startsWith('api/uploads/'))) {
      final code = response.context['anx.errorCode'];
      record(_category(path),
          durationMs: watch.elapsedMilliseconds,
          httpStatus: response.statusCode,
          code: code is String ? code : null);
    }
    return response;
  }

  static LogCategory _category(String path) => switch (path.split('/')) {
        ['api', 'services', 'test-search' || 'search'] ||
        ['api', 'search', ...] =>
          LogCategory.search,
        ['api', 'services', 'test-ai' || 'model', ...] => LogCategory.model,
        ['api', 'services', 'mineru', ...] ||
        ['api', 'pdf', ...] =>
          LogCategory.ocr,
        ['api', 'comics', _, 'translate', _] ||
        ['api', 'translate', ...] =>
          LogCategory.translate,
        ['api', 'tts', ...] => LogCategory.tts,
        ['api', 'ai', ...] => LogCategory.chat,
        ['api', 'sync' || 'blobs', ...] => LogCategory.sync,
        ['api', 'admin', 'backup' || 'backups', ...] => LogCategory.backup,
        ['api', 'preferences' || 'services' || 'devices' || 'web', ...] =>
          LogCategory.settings,
        [
          'api',
          'books',
          _,
          'opened' || 'progress' || 'reading-time' || 'notes',
          ...
        ] ||
        ['api', 'notes' || 'reading-data' || 'reading-time', ...] =>
          LogCategory.reading,
        [
          'api',
          'books' || 'uploads' || 'comics' || 'groups' || 'tags' || 'import',
          ...
        ] =>
          LogCategory.library,
        _ => LogCategory.service,
      };
}
