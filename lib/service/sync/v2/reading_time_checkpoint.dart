import 'dart:convert';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sync_meta_store.dart';
import 'sync_v2_merger.dart';

/// The library and sync metadata are two SQLite files. Save the attribution
/// with the visible totals, then replay it before measuring local increments.
/// Both the counters and the local library are shared across account switches.
class ReadingTimeCheckpoint {
  static const _table = 'anx_pending_time_apply';

  static Future<void> record(Transaction txn, SyncV2MergeOutcome result,
      String installation, String? restore, Iterable<String> handled) async {
    await txn.execute('CREATE TABLE IF NOT EXISTS $_table '
        '(id INTEGER PRIMARY KEY, payload BLOB NOT NULL)');
    final bytes = utf8.encode(jsonEncode({
      'installation': installation,
      'restore': restore,
      'byDevice': result.readingTimeByDevice,
      'totals': result.mergedReadingTotals,
      'cleared': result.readingTimeCleared,
      'handled': handled.toList(),
    }));
    // A long reading history may exceed Android's cursor window.
    const size = 256 * 1024;
    await txn.delete(_table);
    for (var i = 0; i < bytes.length; i += size) {
      await txn.insert(_table, {
        'id': i,
        'payload': bytes.sublist(i, (i + size).clamp(0, bytes.length))
      });
    }
  }

  static Future<void> recover(Database db, SyncMetaStore meta,
      String installation, String? restore) async {
    final exists = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [_table]);
    if (exists.isEmpty) return;
    final rows = await db.query(_table, orderBy: 'id');
    if (rows.isEmpty) return;
    final record = jsonDecode(
            utf8.decode(rows.expand((r) => r['payload'] as List<int>).toList()))
        as Map;
    // A backup may contain a pending record from a different installation
    // or an older restore. Never overwrite this installation's counters.
    if (record['installation'] == installation &&
        record['restore'] == restore) {
      Map<String, Map<String, int>> cells(String key) =>
          (record[key] as Map).map((id, values) =>
              MapEntry(id as String, Map<String, int>.from(values as Map)));
      await meta.saveReadingTimeState(
          cleared: cells('cleared'),
          handled: (record['handled'] as List).cast<String>(),
          countersByDevice: cells('byDevice'),
          appliedTotals: Map<String, int>.from(record['totals'] as Map));
    }
    await finish(db);
  }

  static Future<void> finish(Database db) => db.delete(_table);
}
