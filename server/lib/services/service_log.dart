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

/// A local, paged journal. Never write into a library transaction, its
/// backups or its sync feed. Only fixed categories and known diagnostic codes
/// cross the boundary, including for jobs that outlive the browser.
class ServiceLog {
  ServiceLog(CloudDatabase library, {this.echo = false})
      : _path = p.join(p.dirname(library.dbPath), 'service_log.db'),
        _generation = library.generation;

  static const pageSize = 300;
  final String _path, _generation;
  final bool echo;
  Database? _store;
  bool _closed = false, _clearing = false;
  int? _count, _version;
  static final _categories = LogCategory.values.map((c) => c.name).toSet();
  static const _states = {'ok', 'cancelled', 'error'};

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
        DROP TRIGGER IF EXISTS trim_entries;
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

  Future<void> clear() async {
    if (_clearing) throw const LogChanged();
    _clearing = true;
    try {
      final last =
          _db.select('SELECT max(id) FROM entries').single.values.first;
      if (last == null) return;
      // Preserve entries arriving after confirmation. Yield between writes so
      // large journals don't hold the request isolate or a long write lock.
      const chunk = 2048;
      while (!_closed) {
        _db.execute(
            'DELETE FROM entries WHERE id IN (SELECT id FROM entries WHERE id<=? ORDER BY id LIMIT ?)',
            [last, chunk]);
        _count = null;
        if (_db.updatedRows < chunk ||
            _db.select(
                'SELECT 1 FROM entries WHERE id<=? LIMIT 1', [last]).isEmpty)
          break;
        await Future<void>.delayed(Duration.zero);
      }
      if (_closed) throw const LogChanged();
      _db.execute('VACUUM');
      _db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      _clearing = false;
    }
  }

  Map<String, Object> snapshot({String? before}) {
    int? cursor;
    if (before != null) {
      final pair = before.split('.');
      if (pair.length != 2) throw const FormatException();
      cursor = int.parse(pair.first);
      final at = int.parse(pair.last);
      if (cursor < 1 || at < 0) throw const FormatException();
      if (_db.select('SELECT 1 FROM entries WHERE id=? AND at_ms=?',
          [cursor, at]).isEmpty) {
        throw const LogChanged();
      }
    }
    final rows = cursor == null
        ? _db.select(
            'SELECT * FROM entries ORDER BY id DESC LIMIT ?', [pageSize + 1])
        : _db.select(
            'SELECT * FROM entries WHERE id < ? ORDER BY id DESC LIMIT ?',
            [cursor, pageSize + 1]);
    // A visible journal can refresh repeatedly. Count the whole file only
    // on first read, after clearing or after writes by another connection.
    final version = _db.select('PRAGMA data_version').single[0] as int;
    if (_version != version) {
      _version = version;
      _count = null;
    }
    final total =
        _count ??= _db.select('SELECT count(*) FROM entries').single[0] as int;
    int pages(String property) =>
        _db.select('PRAGMA $property').single.values.first as int;
    return {
      'enabled':
          _db.select('SELECT enabled FROM settings').single['enabled'] == 1,
      'limit': pageSize,
      'total': total,
      'sizeBytes': total == 0
          ? 0
          : pages('page_size') *
              (pages('page_count') - pages('freelist_count')),
      if (rows.length > pageSize)
        'nextBefore':
            '${rows[pageSize - 1]['id']}.${rows[pageSize - 1]['at_ms']}',
      'entries': [
        for (final row in rows.take(pageSize))
          {
            'id': row['id'],
            'atMs': row['at_ms'],
            'category': _categories.contains(row['category'])
                ? row['category']
                : 'service',
            'status': _states.contains(row['status']) ? row['status'] : 'error',
            'durationMs': row['duration_ms'],
            if (row['http_status'] != null) 'httpStatus': row['http_status'],
            // An older writer may have stored an unrecognized diagnostic.
            if (row['code'] != null)
              'code': AiFailure.description(row['code']) == null
                  ? 'failed'
                  : row['code'],
            if (AiFailure.description(row['code']) case final String message)
              'message': message,
          }
      ]
    };
  }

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
      if (_db.updatedRows == 1 && _count != null) _count = _count! + 1;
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

class LogChanged implements Exception {
  const LogChanged();
}
