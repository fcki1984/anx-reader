import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Independent local SQLite store (`sync_meta.db`) that holds all Sync v2
/// metadata (device identity, HLC timestamps, tombstones, per-device reading
/// time counters, remote device caches, undo notices, and diagnostic logs).
/// The library DB also journals pending time edits and interrupted applies.
class SyncMetaStore {
  SyncMetaStore({String? dbPathOverride, this.accountScope})
      : _dbPathOverride = dbPathOverride;

  final String? _dbPathOverride;

  /// Bound once, before the first network request. A late response can never
  /// publish its hashes or decisions into the next account's metadata.
  final String? accountScope;
  Database? _db;
  Future<Database>? _opening;
  bool _legacyChecked = false;
  bool _checkedForOldRecords = false;

  // Keep the v1 schema and the same database file through library restores.
  // The installation and reading totals belong to the shared local library.
  // All remote state, including optional modules and reports, is per account.
  static const _installationKeys = {
    'device_id',
    'device_name',
    'hlc_last',
    _restoreGeneration,
    _clearedKey,
    _handledKey,
    'sync_account_migrated',
  };
  static const _accountMarker = '@account:';
  late final _prefix = accountScope == null
      ? ''
      : '$_accountMarker${base64Url.encode(utf8.encode(accountScope!))}:';

  String _key(String key) =>
      _installationKeys.contains(key) ? key : '$_prefix$key';

  String _filter(String column) =>
      accountScope == null ? '$column NOT GLOB ?' : '$column GLOB ?';
  String get _pattern =>
      accountScope == null ? '$_accountMarker*' : '$_prefix*';

  Future<void> _migrateLegacy(Database db) async {
    if (_legacyChecked || accountScope == null) return;
    final prefs = Prefs();
    if (!_checkedForOldRecords &&
        prefs.legacySyncAccountScope == null &&
        !prefs.hasLegacySyncRecords) {
      final retained = List.filled(_installationKeys.length, '?').join(',');
      final rows = await db.rawQuery(
          'SELECT 1 FROM kv WHERE k NOT GLOB ? AND k NOT IN ($retained) '
          'UNION ALL SELECT 1 FROM entity_meta WHERE entity_type NOT GLOB ? '
          'UNION ALL SELECT 1 FROM remote_devices WHERE device_id NOT GLOB ? '
          'LIMIT 1',
          [
            '$_accountMarker*',
            ..._installationKeys,
            '$_accountMarker*',
            '$_accountMarker*'
          ]);
      if (rows.isNotEmpty ||
          (_dbPathOverride == null &&
              await File(p.join(
                      await getAnxDocumentsPath(), 'ai_history_review.json'))
                  .exists())) {
        await prefs.flagLegacySyncRecords();
      }
      _checkedForOldRecords = true;
    }
    if (prefs.legacySyncAccountScope != accountScope) return;
    await db.transaction((txn) async {
      const key = 'sync_account_migrated';
      final rows = await txn.query('kv', where: 'k = ?', whereArgs: [key]);
      if (rows.isNotEmpty) return;
      // A newer upload before confirmation must not drop either set of
      // acknowledged AI removals. Each ID uses the latest explicit removal.
      const tombstones = 'opt_ai_tombstones_json';
      final deletions = await txn.query('kv',
          where: 'k IN (?, ?)', whereArgs: [tombstones, _key(tombstones)]);
      if (deletions.length == 2) {
        final merged = <String, int>{};
        for (final row in deletions) {
          // Match the optional AI reader's tolerance for damaged values.
          // A malformed AI cache must not prevent opening the core library.
          final raw = row['v'];
          if (raw is! String) continue;
          final Object? values;
          try {
            values = jsonDecode(raw);
          } on FormatException {
            continue;
          }
          if (values is! Map) continue;
          for (final item in values.entries) {
            final value = item.value;
            if (value is! num || !value.isFinite) continue;
            final removedAt = value.toInt();
            merged[item.key] = max(merged[item.key] ?? 0, removedAt);
          }
        }
        await txn.update('kv', {'v': jsonEncode(merged)},
            where: 'k = ?', whereArgs: [_key(tombstones)]);
      }
      // Preserve metadata already written before confirmation. Transactional
      // migration also prevents a reset from later reviving an old tombstone.
      final retained = List.filled(_installationKeys.length, '?').join(',');
      await txn.rawUpdate(
          'UPDATE OR IGNORE kv SET k = ? || k WHERE k NOT GLOB ? '
          'AND k NOT IN ($retained)',
          [_prefix, '$_accountMarker*', ..._installationKeys]);
      for (final (table, column) in const [
        ('entity_meta', 'entity_type'),
        ('remote_devices', 'device_id'),
        ('progress_notices', 'book_key'),
        ('sync_logs', 'level'),
      ]) {
        await txn.rawUpdate(
            'UPDATE OR IGNORE $table SET $column = ? || $column '
            'WHERE $column NOT GLOB ?',
            [_prefix, '$_accountMarker*']);
      }
      await txn.insert('kv', {'k': key, 'v': accountScope});
    });
    _legacyChecked = true;
  }

  // OCR corrections can exceed Android's cursor window. Keep these private
  // conflict copies outside both SQLite and the exported database folder.
  Future<Directory> get readingDataDirectory async {
    final path = _dbPathOverride;
    if (path != null) return Directory('$path.reading');
    final support = await getApplicationSupportDirectory();
    return Directory(p.join(support.path, 'reading_sync_v1'));
  }

  Future<Database> _open() async {
    final current = _db;
    final db = current != null && current.isOpen
        ? current
        : await (_opening ??= _connect().whenComplete(() => _opening = null));
    await _migrateLegacy(db);
    return db;
  }

  Future<Database> _connect() async {
    final dbPath =
        _dbPathOverride ?? p.join(await getAnxDataBasesPath(), 'sync_meta.db');
    final parent = File(dbPath).parent;
    if (!parent.existsSync()) {
      parent.createSync(recursive: true);
    }

    Future<void> onCreate(Database db, int version) async {
      await db.execute(_createSharedBooks);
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

    final Database db;
    if (AnxPlatform.isWindows || AnxPlatform.isLinux || AnxPlatform.isIOS) {
      sqfliteFfiInit();
      db = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: 1,
          singleInstance: false,
          onCreate: onCreate,
        ),
      );
    } else {
      db = await openDatabase(
        dbPath,
        version: 1,
        singleInstance: false,
        onCreate: onCreate,
      );
    }
    try {
      await _prepareSharedBooks(db);
      _db = db;
      return db;
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  static const _createSharedBooks =
      'CREATE TABLE IF NOT EXISTS shared_books (book_key TEXT PRIMARY KEY)';

  static Future<void> _prepareSharedBooks(Database db) async {
    // Older stores have no per-book publication receipts. Retain the books
    // in the last merged library for accounts that had reached a server.
    // Seed once, before a new (possibly failed) upload can change that set.
    if ((await db.rawQuery(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='shared_books'"))
        .isEmpty) {
      await db.transaction((txn) async {
        await txn.execute(_createSharedBooks);
        await txn.execute('''
          INSERT OR IGNORE INTO shared_books
          SELECT entity_key FROM entity_meta
          WHERE (entity_type='book' OR entity_type GLOB '@account:*:book')
            AND (EXISTS (SELECT 1 FROM kv
              WHERE k=substr(entity_type,1,length(entity_type)-4)
                || 'v2_last_uploaded_state_hash')
              OR EXISTS (SELECT 1 FROM remote_devices
                WHERE device_id GLOB substr(entity_type,1,length(entity_type)-4) || '*'
                AND (entity_type!='book' OR device_id NOT GLOB '@account:*')))
        ''');
      });
    }
  }

  Future<void> close() async {
    await _opening;
    await _db?.close();
    _db = null;
  }

  // ---- KV helpers ----

  // Every account sees the same restored library. If A acknowledged the
  // restore globally, B could mistake missing rows for local deletions.
  static const _restoreGeneration = 'library_restore_generation';
  static const _restored = 'library_restored';
  static const _appliedRestore = 'library_restore_applied';

  Future<String?> get restoreGeneration => getKv(_restoreGeneration);

  Future<String?> beginLibraryRestore() async {
    final previous = await getKv(_restoreGeneration);
    await setKv(
        _restoreGeneration, DateTime.now().microsecondsSinceEpoch.toString());
    return previous;
  }

  Future<void> rollbackLibraryRestore(String? previous) =>
      setKv(_restoreGeneration, previous);

  Future<String?> getKv(String key) async {
    if (key == _restored) {
      final generation = await getKv(_restoreGeneration);
      if (generation != null && generation != await getKv(_appliedRestore)) {
        return '1';
      }
      // An interrupted upgrade can still carry the previous one-shot flag.
    }
    key = _key(key);
    final db = await _open();
    final rows = await db.query('kv', where: 'k = ?', whereArgs: [key]);
    if (rows.isEmpty) return null;
    return rows.first['v'] as String?;
  }

  Future<void> setKv(String key, String? value) async {
    if (key == _restored && value == null) {
      final generation = await getKv(_restoreGeneration);
      if (generation != null) await setKv(_appliedRestore, generation);
    }
    key = _key(key);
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
  // bounded history shares the same transaction.
  static const latestReportKey = 'v2_latest_report';
  String get _historyPattern => '${_prefix}v2_report_history_*';

  Future<void> saveReport(String encoded) async {
    final db = await _open();
    await db.transaction((txn) async {
      await txn.insert('kv', {'k': _key(latestReportKey), 'v': encoded},
          conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.insert(
          'kv',
          {
            'k':
                '${_prefix}v2_report_history_${DateTime.now().microsecondsSinceEpoch}',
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
    // Two account stores can open during the same startup. Never let a
    // second caller replace an ID the first already sent to WebDAV.
    final db = await _open();
    return db.transaction((txn) async {
      final rows =
          await txn.query('kv', where: 'k = ?', whereArgs: ['device_id']);
      final saved = rows.firstOrNull?['v'] as String?;
      if (saved != null && saved.trim().isNotEmpty) return saved.trim();
      final id = buf.toString();
      await txn.insert('kv', {'k': 'device_id', 'v': id},
          conflictAlgorithm: ConflictAlgorithm.replace);
      return id;
    });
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

  // The local library survives account switches. These keys only guard a
  // destructive replacement. They confer no access to another account's data.
  Future<void> rememberSharedBooks(Iterable<String> keys) async {
    if (keys.isEmpty) return;
    final batch = (await _open()).batch();
    for (final key in keys) {
      batch.insert('shared_books', {'book_key': key},
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }

  // Read the exact legacy upload snapshot. A book imported while the PUT
  // was running is not part of that snapshot and is still local-only.
  Future<void> rememberLegacySnapshot(String path) async {
    final snapshot =
        await openDatabase(path, readOnly: true, singleInstance: false);
    try {
      final rows =
          await snapshot.query('tb_books', columns: ['file_path', 'file_md5']);
      await rememberSharedBooks(rows.map((row) => SyncKeyBuilder.bookKey(
          filePath: row['file_path'] as String? ?? '',
          fileMd5: row['file_md5'] as String?)));
    } finally {
      await snapshot.close();
    }
  }

  Future<bool> wasBookShared(String? md5, String path,
      {bool discardUnpublished = false}) async {
    final keys = [
      SyncKeyBuilder.bookKey(fileMd5: md5, filePath: path),
      SyncKeyBuilder.bookKey(filePath: path),
    ];
    final db = await _open();
    Future<bool> known(DatabaseExecutor executor) async =>
        (await executor.query('shared_books',
                where: 'book_key IN (?, ?)', whereArgs: keys, limit: 1))
            .isNotEmpty;
    if (!discardUnpublished) return known(db);
    return db.transaction((txn) async {
      if (await known(txn)) return true;
      // A first PUT may have failed after writing entity_meta. Otherwise
      // its missing-row recovery would recreate the local-only edition.
      await txn.delete('entity_meta',
          where: "(entity_type='book' OR entity_type GLOB '@account:*:book') "
              'AND entity_key IN (?, ?)',
          whereArgs: keys);
      return false;
    });
  }

  Future<Map<String, Map<String, dynamic>>> loadEntityMeta(
    String entityType,
  ) async {
    final db = await _open();
    final rows = await db.query(
      'entity_meta',
      where: 'entity_type = ?',
      whereArgs: ['$_prefix$entityType'],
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
      await txn.delete('entity_meta',
          where: _filter('entity_type'), whereArgs: [_pattern]);
      final batch = txn.batch();
      void addAll<T>(
        String type,
        Map<String, T> items,
        Map<String, dynamic> Function(T) toJson,
      ) {
        for (final entry in items.entries) {
          batch.insert('entity_meta', {
            'entity_type': '$_prefix$type',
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
    final rows = await db.query('remote_devices',
        where: _filter('device_id'), whereArgs: [_pattern]);
    final out = <String, CachedRemoteDevice>{};
    for (final row in rows) {
      final devId = (row['device_id'] as String).substring(_prefix.length);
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
        'device_id': '$_prefix${device.deviceId}',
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
        'book_key': '$_prefix${notice.bookKey}',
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
      whereArgs: ['$_prefix$bookKey'],
    );
    if (rows.isEmpty) return null;
    await db.delete(
      'progress_notices',
      where: 'book_key = ?',
      whereArgs: ['$_prefix$bookKey'],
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
        'level': '$_prefix$level',
        'summary': summary,
        'details': details,
      });
      // Keep the latest 100 entries.
      await db.execute('''
        DELETE FROM sync_logs
        WHERE ${_filter('level')} AND id NOT IN (
          SELECT id FROM sync_logs WHERE ${_filter('level')} ORDER BY id DESC LIMIT 100
        )
      ''', [_pattern, _pattern]);
    } catch (_) {}
  }

  Future<List<SyncDiagnosticEntry>> listLogs({int limit = 50}) async {
    final db = await _open();
    final rows = await db.query(
      'sync_logs',
      where: _filter('level'),
      whereArgs: [_pattern],
      orderBy: 'id DESC',
      limit: limit,
    );
    return rows
        .map(
          (r) => SyncDiagnosticEntry(
            timestampIso: r['timestamp'] as String? ?? '',
            level: (r['level'] as String).substring(_prefix.length),
            summary: r['summary'] as String? ?? '',
            details: r['details'] as String?,
          ),
        )
        .toList(growable: false);
  }

  /// Re-fetch peers and republish this account's snapshots. Keep the actual
  /// merge baselines, including entity versions, deletion decisions and time
  /// counters. They may be the only copy of an edit made while offline.
  Future<void> resetSyncState() async {
    final db = await _open();
    await db.transaction((txn) async {
      const caches = [
        'v2_last_uploaded_state_hash',
        'v2_last_published_manifest',
        'files.checked',
        'v2_last_sync_iso',
        'opt_ai_last_hash',
        'opt_settings_last_hash',
      ];
      final placeholders = List.filled(caches.length, '?').join(',');
      await txn.delete('kv',
          where: 'k IN ($placeholders)', whereArgs: caches.map(_key).toList());
      await txn.delete('kv',
          where: 'k GLOB ?', whereArgs: [_key('preference.sent.*')]);
      await txn.delete('remote_devices',
          where: _filter('device_id'), whereArgs: [_pattern]);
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
