import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';

import '../db/cloud_database.dart';
import '../db/schema.dart';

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
  static PdfCorrections read(CloudDatabase db, String? fileMd5,
      {int? onlyPage, ({int first, int last})? pageRange}) {
    final id = bookId(fileMd5 ?? '');
    final result = PdfCorrections._(id);
    if (fileMd5 == null || fileMd5.isEmpty) return result;
    // Retain every revision marker, including tombstones outside the range,
    // but do not load unrelated page data into a chapter read.
    final payload = onlyPage != null
        ? 'CASE WHEN item_key=? THEN payload_json END'
        : pageRange != null
            ? 'CASE WHEN CAST(substr(item_key,${id.length + 2}) AS INTEGER) BETWEEN ? AND ? THEN payload_json END'
            : 'payload_json';
    final rows = db.db.select('''
      SELECT item_key, $payload AS payload_json,
        server_seq FROM reading_data_items
      WHERE kind='corrections' AND item_key >= ? AND item_key < ?
      ORDER BY item_key
    ''', [
      if (onlyPage != null)
        '$id/$onlyPage'
      else if (pageRange != null) ...[pageRange.first, pageRange.last],
      '$id/',
      '${id}0'
    ]);
    var seq = 0;
    for (final row in rows) {
      final current = row['server_seq'] as int;
      if (current > seq) seq = current; // includes deletions
      if (row['payload_json'] == null) continue;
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

/// One immutable snapshot of the reading layers for a particular PDF edition.
/// Keep the public correction record (including legacy crops and conflicts)
/// intact. Only nonempty whole-page text can become the page's body.
class PdfReadingText {
  const PdfReadingText({
    this.id = '',
    this.revision = '',
    this.corrections = const {},
    this.partialPages = const {},
    this.machine = const {},
  });

  final String id, revision;
  final Map<int, String> corrections, machine;
  final Set<int> partialPages;

  String page(int number, String original) {
    final corrected = corrections[number]?.trim();
    if (!partialPages.contains(number) &&
        corrected != null &&
        corrected.isNotEmpty) {
      return corrected;
    }
    final ocr = machine[number]?.trim();
    return ocr != null && ocr.isNotEmpty ? ocr : original.trim();
  }

  // Use exactly the expression checked by fts_current, including tombstones.
  static const _state = '''
    SELECT $pdfReadingRevisionSql AS revision,w.book_key AS work
    FROM books b CROSS JOIN (SELECT ? AS ocr_id) x
    $pdfReadingJoinSql
    WHERE b.book_key=? AND b.file_sha256=? AND b.file_md5 IS ?
      AND lower(b.format)='pdf' AND b.is_deleted=0
  ''';

  bool current(CloudDatabase db, String key, String sha, String? md5) =>
      db.db.select(_state, [id, key, sha, md5]).firstOrNull?['revision'] ==
      revision;

  static PdfReadingText read(
      CloudDatabase db, String key, String sha, String? md5,
      {int? onlyPage, ({int first, int last})? pageRange}) {
    final edits =
        PdfCorrections.read(db, md5, onlyPage: onlyPage, pageRange: pageRange);
    final state = db.db.select(_state, [edits.id, key, sha, md5]).single;
    final machine = <int, String>{};
    if (state['work'] != null) {
      // Discard line geometry as each page is read. A long scan shouldn't
      // materialize the whole JSON archive in memory just to get its text.
      final stmt = db.db.prepare('''
        SELECT page,data_json FROM pdf_ocr_pages
        WHERE book_key=? AND file_sha256=? AND partial=0
        ${onlyPage != null ? 'AND page=?' : pageRange != null ? 'AND page BETWEEN ? AND ?' : ''}
      ''');
      try {
        final rows = stmt.selectCursor([
          key,
          sha,
          if (onlyPage != null)
            onlyPage
          else if (pageRange != null) ...[pageRange.first, pageRange.last]
        ]);
        while (rows.moveNext()) {
          final row = rows.current;
          final page = row['page'] as int;
          final data = jsonDecode(row['data_json'] as String) as Map;
          if (data['partial'] == true) continue;
          final lines = data['lines'] as List;
          final text =
              lines.map((line) => line['text'] as String).join('\n').trim();
          if (text.isNotEmpty) machine[page] = text;
        }
      } finally {
        stmt.dispose();
      }
    }
    return PdfReadingText(
      id: edits.id,
      revision: state['revision'] as String,
      corrections: edits.pages,
      partialPages: edits.partialPages,
      machine: machine,
    );
  }
}
