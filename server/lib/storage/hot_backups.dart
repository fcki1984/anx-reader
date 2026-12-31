import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../db/cloud_database.dart';
import '../services/service_log.dart';

enum BackupError implements Exception {
  busy,
  changed,
  invalidName,
  missing,
}

/// One daily slot per library. Only the serving process creates the timer.
/// Large SQLite reads, validation and file maintenance stay off the request
/// isolate and off the library's write queue.
class HotBackups {
  HotBackups(this._db, {DateTime Function()? clock, this.logs})
      : _clock = clock ?? DateTime.now,
        _files = _BackupFiles(_db.dbPath, _db.libraryId) {
    final raw = _db.getMeta(_key);
    if (raw.isNotEmpty) {
      _schedule = jsonDecode(raw) as Map<String, dynamic>;
      if (_schedule['last']?['state'] == 'running') {
        // A transient failure writing this display state must not prevent
        // server startup. The next edit or run persists the updated status.
        _schedule['last']['state'] = 'interrupted';
      }
    }
    _arm();
  }

  static const _key = 'hot_backup_schedule';
  final CloudDatabase _db;
  final ServiceLog? logs;
  final _BackupFiles _files;
  final DateTime Function() _clock;
  bool _closed = false;
  Timer? _timer;
  Completer<void>? _active;
  Map<String, dynamic> _schedule = {
    'revision': 0,
    'enabled': false,
    'time': '03:00',
    'utcOffsetMinutes': 0,
    'maxCount': 7,
  };

  Map<String, dynamic> get schedule => Map.unmodifiable(_schedule);

  void _save(Map<String, dynamic> value) {
    _db.setMeta(_key, jsonEncode(value));
    _schedule = value;
  }

  static int _next(DateTime now, String time, int offset) {
    final zone = Duration(minutes: offset);
    final day = now.toUtc().add(zone);
    final [hour, minute] = time.split(':').map(int.parse).toList();
    final slot =
        DateTime.utc(day.year, day.month, day.day, hour, minute).subtract(zone);
    return slot.isAfter(now)
        ? slot.millisecondsSinceEpoch
        : slot.millisecondsSinceEpoch + Duration.millisecondsPerDay;
  }

  Map<String, dynamic> configure(Map<String, dynamic> body) {
    final enabled = body['enabled'],
        time = body['time'],
        offset = body['utcOffsetMinutes'],
        count = body['maxCount'],
        revision = body['revision'];
    if (enabled is! bool ||
        time is! String ||
        !RegExp(r'^([01]\d|2[0-3]):[0-5]\d$').hasMatch(time) ||
        offset is! int ||
        offset < -720 ||
        offset > 840 ||
        count is! int ||
        count < 1 ||
        count > 365 ||
        revision is! int ||
        revision < 0) {
      throw const FormatException();
    }
    if (revision != _schedule['revision']) throw BackupError.changed;
    if (_closed || _active != null) throw BackupError.busy;
    _save({
      'revision': revision + 1,
      'enabled': enabled,
      'time': time,
      'utcOffsetMinutes': offset,
      'maxCount': count,
      if (enabled) 'nextRunMs': _next(_clock(), time, offset),
      if (_schedule['last'] != null) 'last': _schedule['last'],
    });
    _arm();
    return schedule;
  }

  void _arm() {
    _timer?.cancel();
    if (_closed || !_schedule['enabled']) return;
    final int delay = _schedule['nextRunMs'] - _clock().millisecondsSinceEpoch;
    _timer = Timer(Duration(milliseconds: delay), check);
  }

  void _record(String state, int at, {int? next}) {
    _save({
      ..._schedule,
      if (next != null) 'nextRunMs': next,
      'last': {'state': state, 'atMs': at},
    });
  }

  Future<void> check() async {
    if (_closed || !_schedule['enabled']) return;
    final now = _clock(), at = now.millisecondsSinceEpoch;
    if (at < _schedule['nextRunMs']) {
      _arm();
      return;
    }
    // Reserve tomorrow before touching the filesystem. Even after several
    // missed days or a restart during VACUUM, run at most once for this slot.
    try {
      final busy = _active != null;
      _record(busy ? 'busy' : 'running', at,
          next: _next(now, _schedule['time'], _schedule['utcOffsetMinutes']));
      if (busy) {
        logs?.record(LogCategory.backup, durationMs: 0, code: 'failed');
      } else {
        await _exclusive(() async {
          final watch = Stopwatch()..start();
          var state = 'success';
          try {
            await _files.create(now, retain: _schedule['maxCount']);
          } catch (_) {
            state = 'failed';
          }
          logs?.record(LogCategory.backup,
              durationMs: watch.elapsedMilliseconds,
              code: state == 'success' ? null : 'failed');
          _record(state, at);
        });
      }
      _arm();
    } catch (_) {
      // A full disk can even prevent saving the reservation. Don't start
      // work without it or spin on an expired timer.
      _schedule = {
        ..._schedule,
        'last': {'state': 'failed', 'atMs': at}
      };
      logs?.record(LogCategory.backup, durationMs: 0, code: 'failed');
      _timer?.cancel();
      if (!_closed) _timer = Timer(const Duration(minutes: 1), check);
    }
  }

  Future<T> _exclusive<T>(Future<T> Function() task) async {
    if (_active != null || _closed) throw BackupError.busy;
    final active = _active = Completer<void>();
    try {
      return await task();
    } finally {
      _active = null;
      active.complete();
    }
  }

  // A CLI backup must be identifiable as manual, without starting a
  // second scheduler or marking a live server's current run interrupted.
  static Future<File> createManualSnapshot(CloudDatabase db) async {
    final files = _BackupFiles(db.dbPath, db.libraryId);
    final row = await files.create(DateTime.now());
    return File(p.join(files.root, row['fileName']));
  }

  Future<List<Map<String, dynamic>>> list() => Isolate.run(_files.list);
  Future<Map<String, dynamic>> create() =>
      _exclusive(() => _files.create(_clock()));
  Future<void> delete(String name) => _exclusive(() => _files.delete(name));

  Future<void> close() async {
    _closed = true;
    _timer?.cancel();
    await _active?.future;
  }
}

// Only strings cross isolates. Never pass a live database handle to a worker.
class _BackupFiles {
  _BackupFiles(this.source, this.library);
  final String source, library;
  String get root => p.join(p.dirname(p.dirname(source)), 'backups');
  static final _pattern = RegExp(
      r'^anx_cloud_(?:(manual|scheduled)_)?(\d{4}-\d\d-\d\dT\d\d)-(\d\d)-(\d\d)-(\d{3}(?:\d{3})?)Z\.db$');

  static String _stamp(DateTime value) =>
      value.toUtc().toIso8601String().replaceAll(':', '-').replaceAll('.', '-');

  static FileSystemEntityType _type(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false);

  bool _directory({bool create = false}) {
    if (_type(root) == FileSystemEntityType.notFound) {
      if (!create) return false;
      Directory(root).createSync();
    }
    if (_type(root) != FileSystemEntityType.directory) {
      throw const FileSystemException('Invalid backup directory');
    }
    return true;
  }

  // Never identify a backup from its filename alone. A renamed file or a
  // legacy snapshot renamed to look scheduled must not enter rotation.
  Map<String, dynamic>? _inspect(String name) {
    final match = _pattern.firstMatch(name);
    if (match == null) return null;
    final created =
        DateTime.tryParse('${match[2]}:${match[3]}:${match[4]}.${match[5]}Z');
    if (created == null || !name.endsWith('_${_stamp(created)}.db'))
      return null;
    final file = File(p.join(root, name));
    if (_type(file.path) != FileSystemEntityType.file) return null;
    try {
      final db = sqlite3.open(
          file.absolute.uri
              .replace(queryParameters: {'immutable': '1'}).toString(),
          uri: true,
          mode: OpenMode.readOnly);
      try {
        final meta = {
          for (final row in db.select("SELECT key,value FROM server_meta "
              "WHERE key IN ('pending_restore','library_id','hot_backup_name')"))
            row['key']: row['value'],
        };
        if (meta['pending_restore'] != '1' ||
            meta['library_id'] != library ||
            meta['hot_backup_name'] != (match[1] == null ? null : name)) {
          return null;
        }
        return {
          'fileName': name,
          'sizeBytes': file.lengthSync(),
          'createdAtMs': created.millisecondsSinceEpoch,
          'type': match[1] ?? 'legacy',
        };
      } finally {
        db.dispose();
      }
    } on SqliteException {
      return null;
    } on PathNotFoundException {
      return null;
    }
  }

  List<Map<String, dynamic>> list() {
    if (!_directory()) return [];
    final rows = <Map<String, dynamic>>[];
    for (final entry in Directory(root).listSync(followLinks: false)) {
      if (entry is! File) continue;
      final row = _inspect(p.basename(entry.path));
      if (row != null) rows.add(row);
    }
    rows.sort((a, b) => (b['createdAtMs'] as int).compareTo(a['createdAtMs']));
    return rows;
  }

  Future<void> delete(String name) => Isolate.run(() => _remove(name));

  void _remove(String name) {
    if (!_pattern.hasMatch(name)) throw BackupError.invalidName;
    if (!_directory() || _inspect(name) == null) throw BackupError.missing;
    File(p.join(root, name)).deleteSync();
  }

  Future<Map<String, dynamic>> create(DateTime now, {int? retain}) =>
      Isolate.run(() => _create(now, retain));

  Map<String, dynamic> _create(DateTime now, int? retain) {
    _directory(create: true);
    final type = retain == null ? 'manual' : 'scheduled';
    final name = 'anx_cloud_${type}_${_stamp(now)}.db';
    final path = p.join(root, name);
    final stage = Directory(root).createTempSync('.snapshot-');
    final int latestSeq;
    try {
      final temp = File(p.join(stage.path, name));
      final db = sqlite3.open(source, mode: OpenMode.readOnly);
      try {
        db.execute('PRAGMA busy_timeout=5000');
        CloudDatabase.writeHotSnapshot(db, temp.path, managedName: name);
      } finally {
        db.dispose();
      }
      final copy = sqlite3.open(temp.path, mode: OpenMode.readOnly);
      try {
        if (copy.select('PRAGMA quick_check').single.values.first != 'ok') {
          throw StateError('Backup validation failed');
        }
        // Live writes are allowed throughout VACUUM. Report the actual
        // snapshot's sequence, not a possibly newer value from the live DB.
        latestSeq = int.parse(copy
            .select("SELECT value FROM server_meta WHERE key='latest_seq'")
            .single['value']);
      } finally {
        copy.dispose();
      }
      if (!_directory() || _type(path) != FileSystemEntityType.notFound) {
        throw BackupError.busy;
      }
      temp.renameSync(path);
    } finally {
      stage.deleteSync(recursive: true);
    }
    final row = _inspect(name);
    if (row == null) throw StateError('Backup not readable');
    if (retain != null) {
      // Always protect the newly published file, even after a clock change.
      final previous = list().where(
          (item) => item['type'] == 'scheduled' && item['fileName'] != name);
      for (final old in previous.skip(retain - 1)) {
        _remove(old['fileName']);
      }
    }
    return {...row, 'latestSeq': latestSeq};
  }
}
