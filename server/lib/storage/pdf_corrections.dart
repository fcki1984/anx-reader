import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';

import '../db/cloud_database.dart';

/// Mirrors PdfOcrSession.open(fileMd5) and OcrStore's per-page file names.
/// Only human edits are shared. Do not mix machine caches into reading data.
class PdfCorrections {
  PdfCorrections._(this.id);
  final String id;
  final items = <Map<String, dynamic>>[];
  final pages = <int, String>{};
  final partialPages = <int>{};
  String revision = 'pdf-v2:0';

  static String bookId(String md5) =>
      sha256.convert(utf8.encode(md5)).toString();
  static String version(ThoughtVersions versions) =>
      sha256.convert(utf8.encode(jsonEncode(versions.toJson()))).toString();
  static PdfCorrections read(CloudDatabase db, String? fileMd5) {
    final id = bookId(fileMd5 ?? '');
    final result = PdfCorrections._(id);
    if (fileMd5 == null || fileMd5.isEmpty) return result;
    final rows = db.db.select('''
      SELECT item_key, payload_json, server_seq FROM reading_data_items
      WHERE kind='corrections' AND item_key >= ? AND item_key < ?
      ORDER BY item_key
    ''', ['$id/', '${id}0']);
    var seq = 0;
    for (final row in rows) {
      final current = row['server_seq'] as int;
      if (current > seq) seq = current; // includes deletions
      final key = row['item_key'] as String;
      final page = int.tryParse(key.substring(id.length + 1));
      if (page == null || page < 1) continue;
      final versions = ThoughtVersions.fromJson(
          jsonDecode(row['payload_json'] as String) as Map);
      final raw = versions.visible;
      if (raw == null || versions.deleted) continue;
      final data = jsonDecode(raw) as Map;
      final lines = data['lines'] as List;
      result.pages[page] =
          lines.map((line) => line['text'] as String).join('\n');
      if (data['partial'] == true) result.partialPages.add(page);
      result.items.add({
        'id': key,
        'data': data,
        'hasConflict': versions.pending,
        'revision': version(versions),
        if (versions.pending)
          'versions': [
            for (final stamp in versions.ordered)
              if (versions.heads[stamp] case final String raw)
                jsonDecode(raw)
              else
                null
          ],
      });
    }
    result.revision = 'pdf-v2:$seq';
    return result;
  }
}
