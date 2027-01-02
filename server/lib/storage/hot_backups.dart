import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../db/cloud_database.dart';
import '../services/service_log.dart';
import '../services/daily_retry.dart';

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
  bool _closed = false, _checking = false;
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
        revision is! int ||
        revision < 0) {
      throw const FormatException();
    }
    if (revision != _schedule['revision']) throw BackupError.changed;
    // Turning the timer off is safe even while a snapshot is being
    // published. Never cancel SQLite mid-copy or start another one.
    if (_closed || (_active != null && enabled)) throw BackupError.busy;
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
    if (_closed || _checking || !_schedule['enabled']) return;
    final int delay = _schedule['nextRunMs'] - _clock().millisecondsSinceEpoch;
    _timer = Timer(Duration(milliseconds: delay), check);
  }

  Future<void> check() async {
    if (_closed || _checking || !_schedule['enabled']) return;
    final now = _clock(), at = now.millisecondsSinceEpoch;
    final int due = _schedule['nextRunMs'];
    if (at < due) {
      _arm();
      return;
    }
    _timer?.cancel();
    _checking = true;
    final watch = Stopwatch()..start();
    final slot = _next(now, _schedule['time'], _schedule['utcOffsetMinutes']) -
        Duration.millisecondsPerDay;
    // A receipt from an older slot cannot satisfy a later day's backup.
    final previous = _schedule['dueAtMs'] as int? ?? due;
    final pending = previous < slot ? slot : previous;
    if (previous < slot) {
      _schedule = {..._schedule}
        ..remove('snapshotName')
        ..remove('failures');
    }
    final failures = _schedule['failures'] as int? ?? 0;
    // A catch-up may run across today's scheduled time. Compute the next
    // slot from the attempt's start, so an elapsed slot stays due.
    final nextSlot = slot + Duration.millisecondsPerDay;
    Map<String, dynamic> state(String result, int next) => {
          ..._schedule,
          if (_schedule['enabled']) 'nextRunMs': next,
          'last': {'state': result, 'atMs': at},
        };
    try {
      if (_active != null) {
        logs?.record(LogCategory.backup, operation: LogOperation.scheduleBackup,
            durationMs: watch.elapsedMilliseconds, level: LogLevel.warning, code: 'backup_busy');
        _save({
          ...state('busy', retryAt(at, nextSlot, 0)),
          'dueAtMs': pending,
        });
        return;
      }
      await _exclusive(() async {
        final count = _schedule['maxCount'] as int;
        final name = _schedule['snapshotName'] as String?;
        // A crash can happen after publication but before rotation or saving
        // the receipt. Verify our own exact file before doing another VACUUM.
        if (name == null || !await _files.resume(name, count)) {
          if (!_schedule['enabled']) return;
          _save({
            ...state('running', at),
            'dueAtMs': pending,
            'snapshotName': _BackupFiles.scheduledName(now),
          });
          // A rejected receipt cannot count towards the number of good
          // copies to retain when its replacement is published.
          await _files.create(now, retain: count, rejected: name);
        }
        final completed = state('success', nextSlot)
          ..remove('dueAtMs')
          ..remove('snapshotName')
          ..remove('failures');
        _save(completed);
        logs?.record(LogCategory.backup, operation: LogOperation.scheduleBackup,
            durationMs: watch.elapsedMilliseconds);
      });
    } catch (_) {
      // The persisted due time remains recoverable even if a full disk
      // prevents recording the failure or the initial reservation.
      final failed = {
        ...state('failed',
            retryAt(_clock().millisecondsSinceEpoch, nextSlot, failures + 1)),
        if (_schedule['enabled']) ...{
          'dueAtMs': pending,
          'failures': failures + 1,
        },
      };
      try {
        _save(failed);
      } catch (_) {
        _schedule = failed;
      }
      logs?.record(LogCategory.backup, operation: LogOperation.scheduleBackup,
          durationMs: watch.elapsedMilliseconds, code: 'backup_retry');
    } finally {
      _checking = false;
      _arm();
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
  Map<String, dynamic>? _inspect(String name, {bool verify = false}) {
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
        if (verify && db.select('PRAGMA quick_check(1)').single[0] != 'ok') {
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

  static String scheduledName(DateTime now) =>
      'anx_cloud_scheduled_${_stamp(now)}.db';

  Future<bool> resume(String name, int retain) => Isolate.run(() {
        if (!_directory()) return false;
        final row = _inspect(name, verify: true);
        if (row == null || row['type'] != 'scheduled') return false;
        _rotate(row['createdAtMs'], retain);
        return true;
      });

  void _rotate(int createdAtMs, int retain, {String? rejected}) {
    // When restoring an older snapshot or after clock rollback, the
    // directory can already contain newer editions. Never rotate those.
    final previous = list().where((item) =>
        item['type'] == 'scheduled' &&
        item['fileName'] != rejected &&
        item['createdAtMs'] < createdAtMs);
    for (final old in previous.skip(retain - 1)) {
      _remove(old['fileName']);
    }
  }

  Future<Map<String, dynamic>> create(DateTime now,
          {int? retain, String? rejected}) =>
      Isolate.run(() => _create(now, retain, rejected));

  Map<String, dynamic> _create(DateTime now, int? retain, String? rejected) {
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
    if (retain != null) _rotate(row['createdAtMs'], retain, rejected: rejected);
    return {...row, 'latestSeq': latestSeq};
  }
}
