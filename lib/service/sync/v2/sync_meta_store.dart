import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Independent local SQLite store (`sync_meta.db`) that holds all Sync v2
/// metadata (device identity, HLC timestamps, tombstones, per-device reading
/// time counters, remote device caches, Calibre bridge baseline, undo notices,
/// and sync diagnostic logs) WITHOUT modifying `app_database.db` schema v7.
class SyncMetaStore {
  SyncMetaStore({String? dbPathOverride}) : _dbPathOverride = dbPathOverride;

  final String? _dbPathOverride;
  Database? _db;

  // OCR corrections can exceed Android's cursor window. Keep these private
  // conflict copies outside both SQLite and the exported database folder.
  Future<Directory> get readingDataDirectory async {
    final path = _dbPathOverride;
    if (path != null) return Directory('$path.reading');
    final support = await getApplicationSupportDirectory();
    return Directory(p.join(support.path, 'reading_sync_v1'));
  }

  Future<Database> _open() async {
    if (_db != null && _db!.isOpen) {
      return _db!;
    }
    final dbPath =
        _dbPathOverride ?? p.join(await getAnxDataBasesPath(), 'sync_meta.db');
    final parent = File(dbPath).parent;
    if (!parent.existsSync()) {
      parent.createSync(recursive: true);
    }

    Future<void> onCreate(Database db, int version) async {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS kv (
          k TEXT PRIMARY KEY,
          v TEXT
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS entity_meta (
          entity_type TEXT NOT NULL,
          entity_key TEXT NOT NULL,
          payload_json TEXT NOT NULL,
          PRIMARY KEY (entity_type, entity_key)
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS reading_time_counters (
          device_id TEXT NOT NULL,
          book_key TEXT NOT NULL,
          date TEXT NOT NULL,
          seconds INTEGER NOT NULL,
          PRIMARY KEY (device_id, book_key, date)
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS reading_time_applied (
          book_key TEXT NOT NULL,
          date TEXT NOT NULL,
          applied_total INTEGER NOT NULL,
          PRIMARY KEY (book_key, date)
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS remote_devices (
          device_id TEXT PRIMARY KEY,
          device_name TEXT NOT NULL,
          platform TEXT NOT NULL,
          last_seen_at TEXT NOT NULL,
          state_hash TEXT,
          ai_hash TEXT,
          settings_hash TEXT,
          cached_state_json TEXT
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS progress_notices (
          book_key TEXT PRIMARY KEY,
          payload_json TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS sync_logs (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          timestamp TEXT NOT NULL,
          level TEXT NOT NULL,
          summary TEXT NOT NULL,
          details TEXT
        )
      ''');
    }

    if (AnxPlatform.isWindows || AnxPlatform.isLinux || AnxPlatform.isIOS) {
      sqfliteFfiInit();
      _db = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: 1,
          singleInstance: false,
          onCreate: onCreate,
        ),
      );
    } else {
      _db = await openDatabase(
        dbPath,
        version: 1,
        singleInstance: false,
        onCreate: onCreate,
      );
    }
    return _db!;
  }

  Future<void> close() async {
    await _db?.close();
    _db = null;
  }

  // ---- KV helpers ----

  Future<String?> getKv(String key) async {
    final db = await _open();
    final rows = await db.query('kv', where: 'k = ?', whereArgs: [key]);
    if (rows.isEmpty) return null;
    return rows.first['v'] as String?;
  }

  Future<void> setKv(String key, String? value) async {
    final db = await _open();
    if (value == null) {
      await db.delete('kv', where: 'k = ?', whereArgs: [key]);
    } else {
      await db.insert(
        'kv',
        {'k': key, 'v': value},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  // Keep the 1.16.5 latest result independent of history clearing. The
  // bounded history shares the same transaction and metadata reset behavior.
  static const latestReportKey = 'v2_latest_report';
  static const _historyPattern = 'v2_report_history_*';

  Future<void> saveReport(String encoded) async {
    final db = await _open();
    await db.transaction((txn) async {
      await txn.insert('kv', {'k': latestReportKey, 'v': encoded},
          conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.insert(
          'kv',
          {
            'k': 'v2_report_history_${DateTime.now().microsecondsSinceEpoch}',
            'v': encoded,
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.rawDelete(
        'DELETE FROM kv WHERE rowid IN (SELECT rowid FROM kv '
        'WHERE k GLOB ? ORDER BY rowid DESC LIMIT -1 OFFSET 30)',
        [_historyPattern],
      );
    });
  }

  Future<List<String>> reportHistory() async {
    final rows = await (await _open()).query('kv',
        columns: ['v'],
        where: 'k GLOB ?',
        whereArgs: [_historyPattern],
        orderBy: 'rowid DESC',
        limit: 30);
    return rows.map((row) => row['v']).whereType<String>().toList();
  }

  Future<void> clearReportHistory() async {
    await (await _open())
        .delete('kv', where: 'k GLOB ?', whereArgs: [_historyPattern]);
  }

  /// Ensures a stable random device ID is persisted on this installation.
  Future<String> getOrCreateDeviceId() async {
    final existing = await getKv('device_id');
    if (existing != null && existing.trim().isNotEmpty) {
      return existing.trim();
    }
    final rnd = Random.secure();
    final buf = StringBuffer('dev_');
    for (var i = 0; i < 8; i++) {
      buf.write(rnd.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    final id = buf.toString();
    await setKv('device_id', id);
    return id;
  }

  Future<String> getOrCreateDeviceName() async {
    final existing = await getKv('device_name');
    if (existing != null && existing.trim().isNotEmpty) {
      return existing.trim();
    }
    String fallback;
    try {
      final host = Platform.localHostname.trim();
      fallback = host.isNotEmpty
          ? '${AnxPlatform.type.name}-$host'
          : AnxPlatform.type.name;
    } catch (_) {
      fallback = AnxPlatform.type.name;
    }
    await setKv('device_name', fallback);
    return fallback;
  }

  Future<void> setDeviceName(String name) async {
    final trimmed = name.trim();
    if (trimmed.isNotEmpty) {
      await setKv('device_name', trimmed);
    }
  }

  Future<HlcClock> loadClock({int Function()? nowMs}) async {
    final deviceId = await getOrCreateDeviceId();
    final raw = await getKv('hlc_last');
    final initial = HlcTimestamp.parse(raw);
    return HlcClock(
      nodeId: deviceId,
      initial: initial,
      nowMs: nowMs,
    );
  }

  Future<void> saveClock(HlcClock clock) async {
    await setKv('hlc_last', clock.current.encode());
  }

  // ---- Entity Metadata ----

  Future<Map<String, Map<String, dynamic>>> loadEntityMeta(
    String entityType,
  ) async {
    final db = await _open();
    final rows = await db.query(
      'entity_meta',
      where: 'entity_type = ?',
      whereArgs: [entityType],
    );
    final result = <String, Map<String, dynamic>>{};
    for (final row in rows) {
      final key = row['entity_key'] as String;
      final raw = row['payload_json'] as String;
      result[key] = jsonDecode(raw) as Map<String, dynamic>;
    }
    return result;
  }

  Future<void> replaceAllEntityMeta({
    required Map<String, SyncBookRecord> books,
    required Map<String, SyncNoteRecord> notes,
    required Map<String, SyncGroupRecord> groups,
    required Map<String, SyncTagRecord> tags,
    required Map<String, SyncBookTagRecord> bookTags,
    required Map<String, SyncThemeRecord> themes,
  }) async {
    final db = await _open();
    await db.transaction((txn) async {
      await txn.delete('entity_meta');
      final batch = txn.batch();
      void addAll<T>(
        String type,
        Map<String, T> items,
        Map<String, dynamic> Function(T) toJson,
      ) {
        for (final entry in items.entries) {
          batch.insert('entity_meta', {
            'entity_type': type,
            'entity_key': entry.key,
            'payload_json': jsonEncode(toJson(entry.value)),
          });
        }
      }

      addAll('book', books, (v) => v.toJson());
      addAll('note', notes, (v) => v.toJson());
      addAll('group', groups, (v) => v.toJson());
      addAll('tag', tags, (v) => v.toJson());
      addAll('book_tag', bookTags, (v) => v.toJson());
      addAll('theme', themes, (v) => v.toJson());
      await batch.commit(noResult: true);
    });
  }

  // ---- Reading Time CRDT Counters ----

  /// Returns `Map<deviceId, Map<'bookKey|date', seconds>>`.
  Future<Map<String, Map<String, int>>> loadAllReadingTimeCounters() async {
    final db = await _open();
    final rows = await db.query('reading_time_counters');
    final out = <String, Map<String, int>>{};
    for (final row in rows) {
      final devId = row['device_id'] as String;
      final bookKey = row['book_key'] as String;
      final date = row['date'] as String;
      final seconds = (row['seconds'] as num?)?.toInt() ?? 0;
      out.putIfAbsent(devId, () => <String, int>{})[
          SyncKeyBuilder.readingTimeKey(bookKey, date)] = seconds;
    }
    return out;
  }

  /// Returns `Map<'bookKey|date', appliedTotalSeconds>` last written to local
  /// `tb_reading_time` so we can compute THIS device's exact new reading delta.
  Future<Map<String, int>> loadAppliedReadingTotals() async {
    final db = await _open();
    final rows = await db.query('reading_time_applied');
    final out = <String, int>{};
    for (final row in rows) {
      final bookKey = row['book_key'] as String;
      final date = row['date'] as String;
      final total = (row['applied_total'] as num?)?.toInt() ?? 0;
      out[SyncKeyBuilder.readingTimeKey(bookKey, date)] = total;
    }
    return out;
  }

  static const _clearedKey = 'reading_time_cleared_v1';
  static const _handledKey = 'reading_time_handled_v1';

  Future<Map<String, Map<String, int>>> loadReadingTimeCleared() async {
    final raw = await getKv(_clearedKey);
    if (raw == null) return {};
    return (jsonDecode(raw) as Map<String, dynamic>).map(
        (key, cells) => MapEntry(key, Map<String, int>.from(cells as Map)));
  }

  Future<Set<String>> handledTimeDeletes() async {
    final raw = await getKv(_handledKey);
    return raw == null ? {} : (jsonDecode(raw) as List).cast<String>().toSet();
  }

  Future<void> saveReadingTimeState({
    Map<String, Map<String, int>> cleared = const {},
    Iterable<String> handled = const [],
    required Map<String, Map<String, int>> countersByDevice,
    required Map<String, int> appliedTotals,
  }) async {
    final db = await _open();
    await db.transaction((txn) async {
      await txn.delete('reading_time_counters');
      await txn.delete('reading_time_applied');
      final batch = txn.batch();
      for (final entry
          in {_clearedKey: cleared, _handledKey: handled.toList()}.entries) {
        batch.insert('kv', {'k': entry.key, 'v': jsonEncode(entry.value)},
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
      for (final devEntry in countersByDevice.entries) {
        final devId = devEntry.key;
        for (final cell in devEntry.value.entries) {
          final parsed = SyncKeyBuilder.parseReadingTimeKey(cell.key);
          if (parsed == null) continue;
          batch.insert('reading_time_counters', {
            'device_id': devId,
            'book_key': parsed.$1,
            'date': parsed.$2,
            'seconds': cell.value,
          });
        }
      }
      for (final totalEntry in appliedTotals.entries) {
        final parsed = SyncKeyBuilder.parseReadingTimeKey(totalEntry.key);
        if (parsed == null) continue;
        batch.insert('reading_time_applied', {
          'book_key': parsed.$1,
          'date': parsed.$2,
          'applied_total': totalEntry.value,
        });
      }
      await batch.commit(noResult: true);
    });
  }

  // ---- Remote Device Cache ----

  Future<Map<String, CachedRemoteDevice>> loadRemoteDevices() async {
    final db = await _open();
    final rows = await db.query('remote_devices');
    final out = <String, CachedRemoteDevice>{};
    for (final row in rows) {
      final devId = row['device_id'] as String;
      out[devId] = CachedRemoteDevice(
        deviceId: devId,
        deviceName: row['device_name'] as String? ?? devId,
        platform: row['platform'] as String? ?? 'unknown',
        lastSeenAt: row['last_seen_at'] as String? ?? '',
        stateHash: row['state_hash'] as String?,
        aiHash: row['ai_hash'] as String?,
        settingsHash: row['settings_hash'] as String?,
        cachedStateJson: row['cached_state_json'] as String?,
      );
    }
    return out;
  }

  Future<void> upsertRemoteDevice(CachedRemoteDevice device) async {
    final db = await _open();
    await db.insert(
      'remote_devices',
      {
        'device_id': device.deviceId,
        'device_name': device.deviceName,
        'platform': device.platform,
        'last_seen_at': device.lastSeenAt,
        'state_hash': device.stateHash,
        'ai_hash': device.aiHash,
        'settings_hash': device.settingsHash,
        'cached_state_json': device.cachedStateJson,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<SyncKnownDeviceInfo>> listKnownDevices() async {
    final map = await loadRemoteDevices();
    final list = map.values
        .map(
          (d) => SyncKnownDeviceInfo(
            deviceId: d.deviceId,
            deviceName: d.deviceName,
            platform: d.platform,
            lastSeenIso: d.lastSeenAt,
            stateHash: d.stateHash,
          ),
        )
        .toList();
    list.sort((a, b) => b.lastSeenIso.compareTo(a.lastSeenIso));
    return list;
  }

  // ---- Progress Jump Undo Notices ----

  Future<void> saveProgressNotice(ProgressJumpNotice notice) async {
    final db = await _open();
    await db.insert(
      'progress_notices',
      {
        'book_key': notice.bookKey,
        'payload_json': jsonEncode(notice.toJson()),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<ProgressJumpNotice?> takeProgressNotice(String bookKey) async {
    final db = await _open();
    final rows = await db.query(
      'progress_notices',
      where: 'book_key = ?',
      whereArgs: [bookKey],
    );
    if (rows.isEmpty) return null;
    await db.delete(
      'progress_notices',
      where: 'book_key = ?',
      whereArgs: [bookKey],
    );
    try {
      final decoded = jsonDecode(rows.first['payload_json'] as String);
      if (decoded is Map) {
        return ProgressJumpNotice.fromJson(
          decoded.map((k, v) => MapEntry(k.toString(), v)),
        );
      }
    } catch (_) {}
    return null;
  }

  // ---- Diagnostic Logs ----

  Future<void> appendLog({
    required String level,
    required String summary,
    String? details,
  }) async {
    try {
      final db = await _open();
      await db.insert('sync_logs', {
        'timestamp': DateTime.now().toIso8601String(),
        'level': level,
        'summary': summary,
        'details': details,
      });
      // Keep the latest 100 entries.
      await db.execute('''
        DELETE FROM sync_logs
        WHERE id NOT IN (
          SELECT id FROM sync_logs ORDER BY id DESC LIMIT 100
        )
      ''');
    } catch (_) {}
  }

  Future<List<SyncDiagnosticEntry>> listLogs({int limit = 50}) async {
    final db = await _open();
    final rows = await db.query(
      'sync_logs',
      orderBy: 'id DESC',
      limit: limit,
    );
    return rows
        .map(
          (r) => SyncDiagnosticEntry(
            timestampIso: r['timestamp'] as String? ?? '',
            level: r['level'] as String? ?? 'info',
            summary: r['summary'] as String? ?? '',
            details: r['details'] as String?,
          ),
        )
        .toList(growable: false);
  }

  /// Resets sync metadata (preserving device_id/device_name) for clean recovery.
  Future<void> resetSyncState() async {
    final db = await _open();
    final devId = await getOrCreateDeviceId();
    final devName = await getOrCreateDeviceName();
    await db.transaction((txn) async {
      await txn.delete('kv');
      await txn.delete('entity_meta');
      await txn.delete('reading_time_counters');
      await txn.delete('reading_time_applied');
      await txn.delete('remote_devices');
      await txn.delete('progress_notices');
      await txn.insert('kv', {'k': 'device_id', 'v': devId});
      await txn.insert('kv', {'k': 'device_name', 'v': devName});
    });
  }
}

class CachedRemoteDevice {
  const CachedRemoteDevice({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.lastSeenAt,
    this.stateHash,
    this.aiHash,
    this.settingsHash,
    this.cachedStateJson,
  });

  final String deviceId;
  final String deviceName;
  final String platform;
  final String lastSeenAt;
  final String? stateHash;
  final String? aiHash;
  final String? settingsHash;
  final String? cachedStateJson;
}
