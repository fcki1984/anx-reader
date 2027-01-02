import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anx_sync_core/epub_extractor.dart' show locateEpubQuote;
import 'package:collection/collection.dart' show lowerBound;
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import '../db/cloud_database.dart';
import '../db/schema.dart' show ftsSourcesVersion;
import '../services/conversation_codec.dart';
import '../services/conversation_search.dart';
import '../storage/blob_store.dart';
import '../storage/book_text_extractor.dart';
import '../storage/pdf_corrections.dart';
import 'index_task.dart';
import 'pdf_coverage.dart';
import 'semantic_index.dart';
import 'search_read.dart';

part 'passage_search.dart';

typedef _PassageBatch = ({
  List<List<Object>> rows,
  bool limited,
  _PdfGaps? gaps,
  String? failure,
  SendPort? next
});

// Compact runs of physical page numbers only, never a second text layer.
class _PdfGaps {
  final ranges = <List<Object>>[];
  int pages = 0, total = 0;

  void add(int page, int pageCount, String reason) {
    total = pageCount;
    pages++;
    if (ranges.isNotEmpty &&
        ranges.last[1] == page - 1 &&
        ranges.last[2] == reason) {
      ranges.last[1] = page;
    } else {
      ranges.add([page, page, reason]);
    }
  }
}

class SearchHit {
  const SearchHit({
    required this.entityType,
    required this.entityKey,
    required this.bookKey,
    required this.title,
    required this.chapter,
    required this.locator,
    required this.snippetPre,
    required this.snippetMatch,
    required this.snippetPost,
    required this.sectionIndex,
    required this.sectionTotal,
    required this.rank,
    this.fileSha256,
    this.coverSha256,
    this.format,
    this.preview,
    this.pdfRevision,
    this.anchor,
    this.matchOffset,
    this.conversation,
    this.sourceKey,
    this.sourceStart,
    this.sourceLength,
  });

  final String entityType; // book | passage | note | ai_session
  final String entityKey;
  final String bookKey;
  final String title;
  final String chapter;
  final String locator;
  final String snippetPre;
  final String snippetMatch;
  final String snippetPost;
  final int sectionIndex;
  final int sectionTotal;
  final double rank;
  final String? fileSha256, coverSha256, format, preview;
  final String? pdfRevision, anchor, sourceKey;
  final int? matchOffset, sourceStart, sourceLength;
  final Map<String, dynamic>? conversation;
  String? get messageId => conversation?['messageId'] as String?;
  String? get answerId => conversation?['answerId'] as String?;

  // Keep the entire indexed row for navigation and adjacent context, but
  // only offer the lines touched by the match as a quotation for the user.
  ({String text, int offset})? get _quote {
    final body = preview, start = matchOffset, marker = anchor;
    if (entityType != 'passage' ||
        body == null ||
        start == null ||
        marker == null) return null;
    final at = _parseAnchor(marker);
    if (at == null ||
        at.length == 0 ||
        start < 0 ||
        start >= body.length ||
        at.length > body.length - start) return null;
    final line = start == 0 ? 0 : body.lastIndexOf('\n', start - 1) + 1;
    final next = body.indexOf('\n', start + at.length);
    final raw = body.substring(line, next < 0 ? body.length : next);
    final left = raw.length - raw.trimLeft().length;
    final text = raw.trim();
    if (text.isEmpty ||
        start < line + left ||
        start + at.length > line + left + text.length) return null;
    return (text: text, offset: start - line - left);
  }

  Map<String, dynamic> toJson() => {
        'entityType': entityType,
        'entityKey': entityKey,
        'bookKey': bookKey,
        'title': title,
        'chapter': chapter,
        'locator': locator,
        'snippet': {
          'pre': snippetPre,
          'match': snippetMatch,
          'post': snippetPost,
        },
        'sectionIndex': sectionIndex,
        'sectionTotal': sectionTotal,
        'rank': rank,
        'fileSha256': fileSha256,
        if (coverSha256 != null) 'coverSha256': coverSha256,
        'format': format,
        'preview': preview,
        if (anchor != null) 'anchor': anchor,
        if (matchOffset != null) 'matchOffset': matchOffset,
        if (pdfRevision != null) 'pdfRevision': pdfRevision,
        if (_quote case final quote?) ...{
          'searchText': quote.text,
          'searchOffset': quote.offset,
        },
        if (conversation case final c?)
          for (final k in const [
            'messageId',
            'answerId',
            'turn',
            'version',
            'role',
            'start',
            'end'
          ])
            if (c[k] != null) k: c[k],
      };
}

/// Full-library SQLite FTS5 indexing & CJK-aware search service covering
/// books metadata, EPUB/PDF/TXT text passages, notes/thoughts, and AI chats.
class FtsSearchService {
  FtsSearchService({
    required this.db,
    required this.blobStore,
  }) {
    _initialize();
    if (db.getMeta('fts_fb2_stream').isEmpty) {
      // Retry only entries blocked by the old byte and structural limits,
      // and only on the next explicit or scheduled indexing request.
      db.db.execute('''
        DELETE FROM fts_boundaries WHERE book_key IN (
          SELECT book_key FROM fts_extraction_errors WHERE reason='fb2Limit'
        )
      ''');
      db.setMeta('fts_fb2_stream', '1');
    }
    if (db.getMeta('fts_metadata_version') != '2') {
      // Older metadata omitted chapter-only bookmarks. Keep unrelated
      // published entries and their ranking intact during the upgrade.
      db.db.execute("""
        INSERT OR IGNORE INTO fts_dirty SELECT 'note', note_key FROM notes
        WHERE is_deleted=0 AND chapter!='' AND trim(content)='' AND trim(coalesce(reader_note,''))=''
      """);
      _classifyLegacyBoundaries(db.db);
      db.setMeta('fts_metadata_version', '2');
    }
    // Queue only older incomplete ebook editions for the next requested
    // rebuild. Their readable rows stay searchable until then.
    if (db.getMeta('fts_epub_sections') != '1') {
      db.db.execute("""
        DELETE FROM fts_boundaries WHERE book_key IN (
          SELECT book_key FROM fts_extraction_errors WHERE reason='epubLimit'
        )
      """);
      db.setMeta('fts_epub_sections', '1');
    }
    if (db.getMeta('fts_full_headings').isEmpty) {
      // Old EPUB/Kindle labels stopped at 256 UTF-16 units. The FB2
      // streaming worker counted code points. Keep rows usable until the
      // next manual or scheduled build, as for other legacy boundaries.
      final pending = <String>{};
      for (final row in db.db.select('''
        SELECT DISTINCT p.book_key,p.chapter_raw FROM fts_sources x
          JOIN fts_passages p ON p.rowid BETWEEN x.first_row AND x.last_row
            AND p.entity_type='passage' AND p.book_key=x.id
        WHERE x.kind='passage' AND x.format IN ('epub','mobi','azw3','fb2','fb2.zip')
          AND length(p.chapter_raw) BETWEEN 128 AND 256
          AND NOT EXISTS (SELECT 1 FROM fts_chapter_starts c
              WHERE c.book_key=p.book_key AND c.section_index=p.section_index)
      ''')) {
        final title = row['chapter_raw'] as String;
        if (title.length == 256 || title.runes.length == 256)
          pending.add(row['book_key']);
      }
      for (final book in pending) {
        db.db.execute('DELETE FROM fts_boundaries WHERE book_key=?', [book]);
      }
      db.setMeta('fts_full_headings', '1');
    }
  }

  late final semantics =
      SemanticIndex(db, blobStore, indexBookIfNeeded, () => building);

  Future<List<SearchHit>> searchSemantic(String query, String model,
      {String? book, int limit = 20, Future<void>? abort}) async {
    final results = await semantics.search(query, model,
        book: book, limit: limit, abort: abort);
    return _semanticHits(results);
  }

  List<SearchHit> _semanticHits(List<SemanticHit> results) =>
      _resolveSemanticHits(db.db, results);

  static List<SearchHit> _resolveSemanticHits(
      Database connection, List<SemanticHit> results) {
    final hits = <SearchHit>[];
    final pdfBooks = <String, Row>{};
    for (final h in results) {
      if (h.format != 'pdf') {
        hits.add(_semanticHit(h));
        continue;
      }
      // A vector's ordinal counts chunks, not pages. Blank pages and pages
      // split into several chunks retain their original physical numbering.
      final source = pdfBooks[h.book] ?? connection.select('''
        SELECT p.section_total,s.revision FROM fts_current s
        JOIN fts_passages p ON p.rowid=s.first_row
        WHERE s.book_key=? AND s.file_sha256=? AND p.book_key=s.book_key
      ''', [h.book, h.sha]).firstOrNull;
      if (source == null) continue;
      pdfBooks[h.book] = source;
      final total = source['section_total'] as int;
      final match = RegExp(r'^epubcfi\(/6/(\d+)\)$').firstMatch(h.locator);
      final step = int.tryParse(match?[1] ?? '');
      if (step == null || step.isOdd || step < 2 || step ~/ 2 > total) continue;
      hits.add(_semanticHit(h,
          sectionIndex: step ~/ 2 - 1,
          sectionTotal: total,
          pdfRevision: source['revision']));
    }
    return hits;
  }

  static SearchHit _semanticHit(SemanticHit h,
          {int? sectionIndex, int? sectionTotal, String? pdfRevision}) =>
      SearchHit(
          entityType: 'passage',
          entityKey: 'semantic:${h.id}:${h.n}',
          anchor: 'semantic:${h.id}:${h.n}',
          sourceKey: h.entityKey,
          sourceStart: h.start,
          sourceLength: h.length,
          bookKey: h.book,
          fileSha256: h.sha,
          format: h.format,
          title: h.title,
          chapter: h.chapter,
          locator: h.locator,
          snippetPre: '',
          snippetMatch: '',
          snippetPost: h.text,
          preview: h.text,
          sectionIndex: sectionIndex ?? h.sectionIndex,
          sectionTotal: sectionTotal ?? h.sectionTotal,
          pdfRevision: pdfRevision,
          rank: h.score);

  /// Snapshot the original and the indexed reading layer. EPUB vectors are
  /// built from the original EPUB and do not require a separate keyword index.
  ({String sha, String? revision})? currentPassageSource(String key,
      {bool semantic = false}) {
    final row = db.db.select('''
      SELECT file_sha256,revision FROM fts_current
      WHERE book_key=? AND passage_count>0
    ''', [key]).firstOrNull;
    if (row != null) {
      return (
        sha: row['file_sha256'] as String,
        revision: row['revision'] as String?
      );
    }
    if (!semantic) return null;
    final original = db.db.select('''
      SELECT b.file_sha256 FROM books b JOIN blobs bl ON bl.sha256=b.file_sha256
      WHERE b.book_key=? AND b.is_deleted=0 AND lower(b.format)='epub'
    ''', [key]).firstOrNull;
    return original == null
        ? null
        : (sha: original['file_sha256'] as String, revision: null);
  }

  /// Re-read a chosen result from the current published index. Never trust a
  /// caller's preview, source book, offsets or location when building a prompt.
  SearchHit? selectedPassage(
      String key, String sha, String entityKey, String anchor,
      {bool paragraph = false}) {
    if (entityKey.startsWith('semantic:')) {
      if (anchor != entityKey) return null;
      final h = semantics.passage(key, entityKey);
      if (h == null || h.book != key || h.sha != sha) return null;
      return _semanticHits([h]).firstOrNull;
    }
    final at = _parseAnchor(anchor);
    if (at == null || at.entity != entityKey) return null;
    final source = db.db.select(
        '$_sources AND s.book_key=? AND s.file_sha256=? AND s.indexed_at_ms=?',
        [key, sha, at.stamp]).firstOrNull;
    if (source == null) return null;
    final row = db.db.select("""
      SELECT rowid,entity_key,body_raw,section_index,section_total,chapter_raw,locator
      FROM fts_passages WHERE rowid BETWEEN ? AND ? AND book_key=?
        AND entity_key=? AND entity_type='passage'
    """, [source['first_row'], source['last_row'], key, entityKey]).firstOrNull;
    if (row == null) return null;
    var text = row['body_raw'] as String;
    if (at.offset >= text.length || _boundary(text, at.offset) != at.offset)
      return null;
    if (at.length > text.length - at.offset) {
      final buffer = StringBuffer(text);
      final continuations = _continuations(source);
      final stmt = db.db.prepare("""
        SELECT entity_key,body_raw,section_index FROM fts_passages
        WHERE rowid>? AND rowid<=? AND book_key=? AND entity_type='passage'
        ORDER BY rowid
      """);
      try {
        final rows = stmt.selectCursor([row['rowid'], source['last_row'], key]);
        while (buffer.length - at.offset < at.length) {
          if (!rows.moveNext()) return null;
          final next = rows.current;
          if (!_plain(source['format']) &&
              row['section_index'] != next['section_index']) return null;
          if (!continuations.contains(_ordinal(next['entity_key'])))
            buffer.write('\n');
          buffer.write(next['body_raw']);
        }
        text = buffer.toString();
      } finally {
        stmt.dispose();
      }
    }
    final end = at.offset + at.length;
    if (_boundary(text, end) != end) return null;
    final matching = text.substring(at.offset, end);
    SearchHit hit(String body, int? start) => SearchHit(
        entityType: 'passage',
        entityKey: entityKey,
        bookKey: key,
        fileSha256: sha,
        title: source['title'],
        format: source['format'],
        pdfRevision: source['revision'],
        chapter: _chapter(db.db, key, row),
        locator: row['locator'],
        sectionIndex: row['section_index'],
        sectionTotal: row['section_total'],
        preview: body,
        anchor: anchor,
        matchOffset: start,
        snippetPre: '',
        snippetMatch: matching,
        snippetPost: '',
        rank: 0);
    final block = hit(text, at.length == 0 ? null : at.offset);
    final point = paragraph ? block._quote : null;
    if (point != null) return hit(point.text, point.offset);
    return block;
  }

  /// Resolve a checked search excerpt into a real range. PDF.js page text and
  /// Poppler output can differ. The reader must resolve those offsets in its
  /// own text layer. Never manufacture a PDF range from a search-row offset.
  Future<String?> selectedLocator(SearchHit hit,
      {bool matchOnly = false}) async {
    final sha = hit.fileSha256, anchor = hit.anchor, body = hit.preview;
    if (sha == null ||
        anchor == null ||
        body == null ||
        body.trim().isEmpty ||
        hit.format != 'epub') return null;
    final current = selectedPassage(hit.bookKey, sha, hit.entityKey, anchor);
    if (current == null) return null;
    if (anchor.startsWith('semantic:')) {
      return current.preview == body && current.locator.startsWith('epubcfi(')
          ? current.locator
          : null;
    }
    final point = _parseAnchor(anchor)!;
    final String quote;
    final int start;
    if (matchOnly && point.length > 0) {
      quote = current.snippetMatch;
      start = point.offset;
    } else {
      if (current.preview != body && current._quote?.text != body) return null;
      quote = body;
      start =
          current.preview == body ? 0 : point.offset - current._quote!.offset;
    }
    final resolved = preview(
        key: hit.bookKey,
        sha: sha,
        id: hit.entityKey,
        query: quote,
        anchor: _anchor(hit.entityKey, start, quote.length, point.stamp),
        beforeOffset: 0,
        afterOffset: 0);
    if (resolved == null ||
        resolved['quote'] != quote ||
        resolved['occurrence'] == null ||
        resolved['path'] == null) return null;
    try {
      final locator = await locateEpubQuote(resolved['path'],
          spineIndex: resolved['spineIndex'],
          href: resolved['href'],
          text: quote,
          occurrence: resolved['occurrence'],
          totalOccurrences: resolved['totalOccurrences']);
      if (db.db.select(
          'SELECT 1 FROM fts_current WHERE book_key=? AND file_sha256=? AND indexed_at_ms=?',
          [hit.bookKey, sha, point.stamp]).isEmpty) return null;
      return locator;
    } on Exception {
      return null;
    }
  }

  /// Follow an authorized citation within this edition's published rows.
  /// PDF pages can have several chunks or none at all. Never jump across
  /// a blank physical page, or guess which of several EPUB hits was meant.
  SearchHit? adjacentPassage(String key, String locator, int direction,
      {String? model, String? anchor}) {
    if (direction.abs() != 1) return null;
    if (anchor != null) {
      if (anchor.startsWith('semantic:')) {
        if (model == null || semantics.selected?.key != model) return null;
        final h = semantics.passage(key, anchor);
        if (h == null) return null;
        if (h.entityKey != null) {
          final source = db.db.select(
              '$_sources AND s.book_key=? AND s.file_sha256=?',
              [key, h.sha]).firstOrNull;
          if (source == null) return null;
          final next = _neighbor(
              db.db,
              source,
              (
                entity: h.entityKey!,
                offset: h.start,
                length: h.length,
                stamp: source['indexed_at_ms'] as int
              ),
              direction);
          if (next != null) return next;
        }
        if (h.format != 'pdf') {
          final next = semantics.passage(key, anchor, offset: direction);
          return next == null ? null : _semanticHit(next);
        }
        locator = h.locator;
      } else {
        final a = _parseAnchor(anchor);
        if (a == null) return null;
        final source = db.db.select(
            '$_sources AND s.book_key=? AND s.indexed_at_ms=?',
            [key, a.stamp]).firstOrNull;
        if (source == null) return null;
        final paragraph = _neighbor(db.db, source, a, direction);
        if (paragraph != null || source['format'] != 'pdf') return paragraph;
        final current = _anchorRow(db.db, source, a.entity);
        if (current == null) return null;
        locator = current['locator'];
      }
    }
    if (locator.isEmpty) return null;
    final source = db.db.select('''
      SELECT s.*,b.title,lower(b.format) AS format FROM fts_current s
      JOIN books b ON b.book_key=s.book_key
      WHERE s.book_key=? AND lower(b.format) IN ('pdf','epub')
    ''', [key]).firstOrNull;
    if (model != null &&
        locator.startsWith('epubcfi(') &&
        source?['format'] != 'pdf') {
      final hit = semantics.adjacentEpub(key, model, locator, direction);
      return hit == null ? null : _semanticHit(hit);
    }
    if (source == null) return null;
    final pdf = source['format'] == 'pdf';
    const within = '''
      FROM fts_passages WHERE rowid BETWEEN ? AND ?
        AND entity_type='passage' AND book_key=?
    ''';
    final range = [source['first_row'], source['last_row'], key];
    final anchors = db.db.select(
        'SELECT rowid,section_index $within AND locator=? LIMIT 2',
        [...range, locator]);
    if (anchors.isEmpty || !pdf && anchors.length != 1) return null;
    final forward = pdf || direction == 1;
    final row = db.db.select('''
      SELECT entity_key,chapter_raw,locator,body_raw,section_index,section_total
      $within AND ${pdf ? 'section_index=?' : direction == 1 ? 'rowid>?' : 'rowid<?'}
      ORDER BY rowid ${forward ? 'ASC' : 'DESC'} LIMIT 1
    ''', [
      ...range,
      pdf ? anchors.first['section_index'] + direction : anchors.first['rowid']
    ]).firstOrNull;
    if (row == null) return null;
    final text = row['body_raw'] as String;
    return SearchHit(
        entityType: 'passage',
        entityKey: row['entity_key'],
        anchor: _anchor(row['entity_key'], 0, 0, source['indexed_at_ms']),
        bookKey: key,
        fileSha256: source['file_sha256'],
        pdfRevision: source['revision'],
        format: source['format'],
        title: source['title'],
        chapter: _chapter(db.db, key, row),
        locator: row['locator'],
        preview: text,
        snippetPre: '',
        snippetMatch: '',
        snippetPost: text,
        sectionIndex: row['section_index'],
        sectionTotal: row['section_total'],
        rank: 0);
  }

  // Resolve a quoted occurrence against the same edition, never against a
  // similarly worded paragraph in a replacement file.
  Map<String, dynamic>? preview(
      {required String key,
      required String sha,
      required String id,
      required String query,
      String? anchor,
      required int beforeOffset,
      required int afterOffset}) {
    if (id.startsWith('semantic:')) {
      if (anchor != null && anchor != id) return null;
      final h = semantics.passage(key, id);
      if (h == null || h.sha != sha) return null;
      if (h.format == 'epub') {
        List<String> context(int direction, int offset) {
          final text = <String>[];
          for (var n = 1; n <= 4; n++) {
            final other =
                semantics.passage(key, id, offset: (offset + n) * direction);
            if (other == null || other.chapter != h.chapter) break;
            text.add(other.text);
          }
          return text;
        }

        return {
          'cfi': h.locator,
          'quote': h.text,
          ..._context(context(-1, beforeOffset), context(1, afterOffset),
              beforeOffset, afterOffset)
        };
      }
      if (h.entityKey == null) return null;
      id = h.entityKey!;
      final stamp = db.db.select(
          'SELECT indexed_at_ms FROM fts_current WHERE book_key=? AND file_sha256=?',
          [key, sha]).firstOrNull;
      if (stamp == null) return null;
      anchor = _anchor(id, h.start, h.text.length, stamp['indexed_at_ms']);
    }
    final source = db.db.select(
        '$_sources AND s.book_key=? AND s.file_sha256=?',
        [key, sha]).firstOrNull;
    if (source == null) return null;
    final row = _anchorRow(db.db, source, id);
    if (row == null) return null;
    final a = anchor == null ? null : _parseAnchor(anchor);
    if (anchor != null &&
        (a == null || a.entity != id || a.stamp != source['indexed_at_ms']))
      return null;
    final epub = source['format'] == 'epub';
    final section = row['section_index'] as int;
    final group = _sections(db.db, source,
            section: _plain(source['format']) ? null : section)
        .firstOrNull;
    if (group == null) return null;
    final i = group.rows.indexWhere((r) => r['entity_key'] == id);
    if (i < 0) return null;
    final text = group.text, body = row['body_raw'] as String;
    final literal = a == null
        ? _Phrase(extractSnippet(body, query).match).matches(body).firstOrNull
        : null;
    final start = group.starts[i] + (a?.offset ?? literal?.$1 ?? 0);
    final end =
        start + (a?.length ?? (literal == null ? 0 : literal.$2 - literal.$1));
    if (start >= group.end(i) || end > text.length || end < start) return null;
    final quote = text.substring(start, end);
    final last = group.rowAt(math.max(start, end - 1));
    final before =
        group.rows.take(i).toList().reversed.skip(beforeOffset).take(4);
    final after = group.rows.skip(last + 1 + afterOffset).take(4);
    final phrase = _Phrase(quote);
    int? occurrence;
    var total = 0;
    void count(_Section part) {
      for (final (x, y) in phrase.matches(part.text)) {
        if (part.rows.first['entity_key'] == group.rows.first['entity_key'] &&
            x == start &&
            y == end) occurrence = total;
        total++;
      }
    }

    if (quote.isNotEmpty) {
      if (epub || _plain(source['format'])) {
        count(group);
      } else {
        for (final part in _sections(db.db, source)) {
          count(part);
        }
      }
    }
    return {
      'quote': quote,
      if (occurrence != null) 'occurrence': occurrence,
      'totalOccurrences': total,
      if (epub) 'path': blobStore.absolutePath(source['rel_path']),
      'spineIndex': section,
      'href': row['locator'],
      'stamp': source['indexed_at_ms'],
      ..._context([for (final r in before) r['body_raw']],
          [for (final r in after) r['body_raw']], beforeOffset, afterOffset),
    };
  }

  static Map<String, dynamic> _context(
          List<String> before, List<String> after, int left, int right) =>
      {
        'before': before.take(3).toList().reversed.join('\n'),
        'after': after.take(3).join('\n'),
        'hasEarlier': before.length > 3,
        'hasLater': after.length > 3,
        if (before.length > 3) 'nextBeforeOffset': left + 3,
        if (after.length > 3) 'nextAfterOffset': right + 3,
      };

  Future<PassagePage> semanticPage(String query, String model,
      {String? book,
      int offset = 0,
      int limit = 20,
      Future<void>? abort}) async {
    final ranked = await semantics.searchPage(query, model,
        book: book, offset: offset, limit: limit, abort: abort);
    final hits = _semanticHits(ranked.hits);
    if (hits.length != ranked.hits.length)
      throw const SemanticUnavailable('原文已更新，请重新检索。');
    return PassagePage(hits, ranked.total, offset, ranked.byBook);
  }

  /// The search never builds missing indexes. Coverage distinguishes books
  /// with no matches from books for which no answer is possible.
  Future<PassagePage> passagePage(String query,
      {String? book,
      String? model,
      int offset = 0,
      int limit = 5,
      bool exact = false,
      Future<void>? abort}) async {
    if (offset < 0 || limit < 1 || book == '')
      throw ArgumentError('Invalid passage page');
    if (exact) model = null;
    if (model != null && semantics.selected?.key != model)
      throw StateError('Local model unavailable');
    final snapshot = _editions(book);
    SemanticPage? ranked;
    bool Function()? stillCurrent;
    if (model != null) {
      final selected = semantics.selected!;
      stillCurrent = semantics.watchEditions(book);
      if (semantics
          .bookStates(selected, book)
          .values
          .any((s) => s.state == 'current')) {
        ranked = await semantics.searchPage(query, model,
            book: book, abort: abort, metadataOnly: true);
      }
    }
    final result = await page(db.dbPath,
        query: query,
        scope: 'passages',
        bookKey: book,
        exact: exact,
        relaxed: !exact,
        offset: offset,
        limit: limit,
        abort: abort,
        semantic: ranked?.hits);
    if (jsonEncode(snapshot) != jsonEncode(_editions(book)) ||
        stillCurrent?.call() == false) {
      throw const SemanticUnavailable('书库或正文索引已更新，请重试。');
    }
    if (ranked != null) {
      final wanted = {
        for (final h in result.hits)
          if (h.entityKey.startsWith('semantic:')) h.entityKey
      };
      final full = semantics.hydrate([
        for (final h in ranked.hits)
          if (wanted.contains('semantic:${h.id}:${h.n}')) h
      ]);
      final restored = {for (final h in _semanticHits(full)) h.entityKey: h};
      if (restored.length != wanted.length)
        throw const SemanticUnavailable('语义索引已更新，请重试。');
      for (final (i, h) in result.hits.indexed) {
        result.hits[i] = restored[h.entityKey] ?? h;
      }
    }
    // A search can explicitly target a comic and still needs its coverage
    // reason. The index-management catalogue lists only the book shelf.
    final books = (catalog(
      book: book,
      includeSemantic: model != null,
      includeComics: true,
    )['books'] as List)
        .cast<Map<String, dynamic>>();
    final coverage = <Map<String, dynamic>>[];
    for (final b in books) {
      final key = b['bookKey'] as String;
      if (book != null && book != key) continue;
      coverage.add({
        for (final k in [
          'bookKey',
          'title',
          'keywords',
          'fileSha256',
          'indexedAtMs',
          'passages',
          'boundaryGaps',
          'gapPages',
          'reason'
        ])
          if (b.containsKey(k)) k: b[k],
        if (snapshot[key]?[2] != null) 'pdfRevision': snapshot[key]![2],
        if (model != null) 'semantic': b['semantic'],
        if (model != null) 'semanticHits': ranked?.byBook[key] ?? 0,
        'keywordHits': (result.keywordCounts ?? result.byBook)[key] ?? 0,
        'hits': result.byBook[key] ?? 0,
      });
    }
    return PassagePage(result.hits, result.total, offset, result.byBook,
        coverage: coverage, ranking: result.ranking);
  }

  Map<String, List<Object?>> _editions(String? book) => {
        for (final r in db.db.select(
            'SELECT book_key,file_sha256,indexed_at_ms,revision FROM fts_current ${book == null ? '' : 'WHERE book_key=?'} ORDER BY book_key',
            [
              if (book != null) book
            ]))
          r['book_key'] as String: [
            r['file_sha256'],
            r['indexed_at_ms'],
            r['revision']
          ]
      };

  Future<List<SearchHit>> searchBook(String book, String query,
      {String? model,
      Future<void>? abort,
      int offset = 0,
      int limit = 5,
      bool exact = false}) async {
    if (currentPassageSource(book, semantic: model != null) == null) return [];
    return (await passagePage(query,
            book: book,
            model: model,
            abort: abort,
            offset: offset,
            limit: limit,
            exact: exact))
        .hits;
  }

  Future<List<SearchHit>> searchLibrary(String query,
          {String? model,
          Future<void>? abort,
          int offset = 0,
          int limit = 5,
          bool exact = false}) async =>
      (await passagePage(query,
              model: model,
              abort: abort,
              offset: offset,
              limit: limit,
              exact: exact))
          .hits;

  /// Fuse by rank, without comparing incompatible BM25 and cosine scores.
  static List<SearchHit> fusePassages(
      List<SearchHit> words, List<SearchHit> ranked) {
    final order = _fusedOrder(
        words.length, (i) => words[i].entityKey, (i) => words[i], ranked);
    return [
      for (final i in order)
        i < words.length ? words[i] : ranked[i - words.length]
    ];
  }

  // An ordinal points into either keyword references or vector metadata.
  // Never retain full keyword bodies just to compute a rank or a tie break.
  static List<int> _fusedOrder(int size, String Function(int) key,
      SearchHit Function(int) read, List<SearchHit> ranked) {
    final sources = <String, List<int>>{};
    final locations = <String, List<int>>{};
    for (final (i, h) in ranked.indexed) {
      if (h.sourceKey != null) {
        (sources[h.sourceKey!] ??= []).add(i);
      } else if (h.snippetPost.isNotEmpty) {
        (locations['${h.bookKey}:${h.locator}'] ??= []).add(i);
      }
    }
    // A pair merges only if neither side has another matching candidate.
    final match = List<int>.filled(ranked.length, -1);
    for (var i = 0; i < size; i++) {
      final direct = sources[key(i)];
      if (direct == null && locations.isEmpty) continue;
      final word = read(i);
      void check(List<int>? candidates) {
        if (candidates == null) return;
        for (final j in candidates) {
          if (_overlaps(word, ranked[j])) match[j] = match[j] == -1 ? i : -2;
        }
      }

      check(direct);
      if (locations.isNotEmpty)
        check(locations['${word.bookKey}:${word.locator}']);
    }
    final shared = <int, int>{};
    for (final (j, i) in match.indexed) {
      if (i >= 0) shared[i] = shared.containsKey(i) ? -1 : j;
    }
    final scores = Float64List(size + ranked.length);
    for (var i = 0; i < size; i++) scores[i] = 1 / (60 + i);
    for (var j = 0; j < ranked.length; j++) scores[size + j] = 1 / (60 + j);
    for (final e in shared.entries) {
      if (e.value < 0) continue;
      scores[e.key] += scores[size + e.value];
      scores[size + e.value] = 0;
    }
    return [
      for (var i = 0; i < scores.length; i++)
        if (scores[i] > 0) i
    ]..sort((a, b) {
        final c = scores[b].compareTo(scores[a]);
        return c == 0 ? a.compareTo(b) : c;
      });
  }

  static bool _overlaps(SearchHit word, SearchHit hit) {
    if (word.bookKey != hit.bookKey ||
        word.fileSha256 != hit.fileSha256 ||
        word.pdfRevision != hit.pdfRevision) return false;
    if (hit.sourceKey != null) {
      final at = word.matchOffset;
      return hit.sourceKey == word.entityKey &&
          at != null &&
          at >= hit.sourceStart! &&
          at < hit.sourceStart! + hit.sourceLength!;
    }
    if (hit.snippetPost.isEmpty) return false;
    if (hit.format != 'pdf') {
      return word.snippetMatch.isNotEmpty &&
          hit.snippetPost.contains(word.snippetMatch);
    }
    // PDF semantic segments are slices of one FTS row. On a long page the
    // same word can occur in a later, unrelated segment of that row.
    if (word.locator != hit.locator || word.preview == null) return false;
    // extractSnippet collapses spaces and uses the first match, falling back
    // to the start of the row for a relaxed query without a literal match.
    final spaces = RegExp(r'\s+');
    final body = word.preview!.replaceAll(spaces, ' ').trim();
    final segment = hit.snippetPost.replaceAll(spaces, ' ').trim();
    final start = body.indexOf(segment);
    final at = body.indexOf(word.snippetMatch);
    return start >= 0 && at >= start && at < start + segment.length;
  }

  final CloudDatabase db;
  final BlobStore blobStore;

  static final _separator = RegExp(r'[\s\p{P}\p{S}]', unicode: true);
  static final RegExp _cjkCharRe = RegExp(
    r'[\u2E80-\u2EFF\u2F00-\u2FDF\u3040-\u30FF\u31F0-\u31FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF\u{20000}-\u{323AF}]',
    unicode: true,
  );

  /// Inserts spaces around every CJK character while preserving ASCII/Latin
  /// words so SQLite FTS5 `unicode61` indexes and matches 1..N char CJK queries
  /// as well as English words with <1ms B-tree lookups.
  static String tokenizeForFts(String input) {
    if (input.isEmpty) return '';
    final out = StringBuffer();
    var prevSpace = true;
    for (final rune in input.runes) {
      final ch = String.fromCharCode(rune);
      if (_cjkCharRe.hasMatch(ch)) {
        if (!prevSpace) out.write(' ');
        out.write(ch);
        out.write(' ');
        prevSpace = true;
      } else if (_separator.hasMatch(ch)) {
        if (!prevSpace) {
          out.write(' ');
          prevSpace = true;
        }
      } else {
        out.write(ch.toLowerCase());
        prevSpace = false;
      }
    }
    return out.toString().trim();
  }

  /// Safely compiles a user search string into an FTS5 MATCH expression.
  /// When [relaxed] is false (default search bar), multi-character CJK runs
  /// become exact phrases (`"初 雪"`). When [relaxed] is true (natural-language
  /// AI Q&A retrieval), CJK runs decompose into overlapping 2-char bigrams
  /// joined with `OR` so BM25 ranks the most relevant book passages first.
  static String buildFtsMatchQuery(String rawQuery, {bool relaxed = false}) {
    final cleaned = rawQuery.trim();
    if (cleaned.isEmpty) return '';

    // Match the index's Unicode words (including Cyrillic FB2 text).
    // Keep an adjacent CJK run separate so it still forms an exact phrase.
    final cjk = _cjkCharRe.pattern;
    final tokenRe =
        RegExp('$cjk+|(?:(?!$cjk)' r'[\p{L}\p{M}\p{N}_])+', unicode: true);
    if (!relaxed) {
      final parts = <String>[];
      for (final m in tokenRe.allMatches(cleaned)) {
        final tok = m.group(0)!;
        if (_cjkCharRe.hasMatch(tok)) {
          final spaced = tok.runes.map(String.fromCharCode).join(' ');
          parts.add('"$spaced"');
        } else {
          final lower = tok.toLowerCase();
          parts.add(lower.length >= 2 ? '"$lower"*' : '"$lower"');
        }
      }
      return parts.join(' ');
    }

    const enStop = {
      'the',
      'and',
      'for',
      'that',
      'this',
      'with',
      'from',
      'what',
      'why',
      'how',
      'who',
      'where',
      'when',
      'does',
      'mean',
      'about',
      'into',
      'are',
    };
    const cjkStop = {
      '什么',
      '怎么',
      '为什么',
      '如何',
      '意思',
      '意味',
      '请问',
      '一下',
      '这个',
      '那个',
      '这里',
      '那里',
      '关于',
      '以及',
      '可以',
      '是否',
    };
    final orTerms = <String>{};
    for (final m in tokenRe.allMatches(cleaned)) {
      final tok = m.group(0)!;
      if (_cjkCharRe.hasMatch(tok)) {
        final chars = tok.runes.map(String.fromCharCode).toList();
        if (chars.length == 1) {
          orTerms.add('"${chars.first}"');
        } else {
          for (var i = 0; i < chars.length - 1; i++) {
            final bg = '${chars[i]}${chars[i + 1]}';
            if (!cjkStop.contains(bg)) {
              orTerms.add('"${chars[i]} ${chars[i + 1]}"');
            }
          }
        }
      } else {
        final lower = tok.toLowerCase();
        if (lower.length >= 2 && !enStop.contains(lower)) {
          orTerms.add('"$lower"*');
        }
      }
    }
    if (orTerms.isEmpty) {
      return buildFtsMatchQuery(cleaned, relaxed: false);
    }
    return orTerms.join(' OR ');
  }

  static ({String pre, String match, String post}) extractSnippet(
    String rawText,
    String rawQuery, {
    int radius = 56,
  }) {
    final compact = rawText.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (compact.isEmpty) return (pre: '', match: '', post: '');

    final lower = compact.toLowerCase();
    final qClean =
        rawQuery.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
    var idx = qClean.isEmpty ? -1 : lower.indexOf(qClean);
    var matchLen = qClean.length;

    if (idx < 0 && qClean.isNotEmpty) {
      final subTokens =
          qClean.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
      for (final tok in subTokens) {
        final i = lower.indexOf(tok);
        if (i >= 0) {
          idx = i;
          matchLen = tok.length;
          break;
        }
      }
    }

    if (idx < 0 && qClean.isNotEmpty) {
      // A relaxed query may only have matched one of its CJK bigrams.
      for (final term in RegExp(r'"([^"]+)"')
          .allMatches(buildFtsMatchQuery(qClean, relaxed: true))) {
        final token = term[1]!.replaceAll(' ', '');
        idx = lower.indexOf(token);
        if (idx >= 0) {
          matchLen = token.length;
          break;
        }
      }
    }
    if (idx < 0) {
      final end = _boundary(compact, math.min(compact.length, radius * 2));
      return (
        pre: compact.substring(0, end) + (end == compact.length ? '' : '…'),
        match: '',
        post: ''
      );
    }
    return _excerpt(compact, idx, idx + matchLen, radius);
  }

  // Legacy indexes have no source-to-row mapping and predate PDF corrections.
  // Initialize once, keeping the pending list across restarts and hot backups.
  void _initialize() {
    final version = db.getMeta('fts_sources_version');
    if (version == ftsSourcesVersion) return;
    if (version == '6') {
      // The upgraded fts_current view already excludes native-first PDFs.
      db.setMeta('fts_sources_version', ftsSourcesVersion);
      return;
    }
    if (version == '3' || version == '4' || version == '5') {
      // Older versions either concatenated historical crops with the original
      // or indexed them separately. Neither layer is reading text now.
      final affected = db.db.select(r'''
        SELECT x.id FROM fts_sources x
        WHERE x.kind='passage' AND x.format='pdf' AND EXISTS (
          SELECT 1 FROM reading_data_items i WHERE i.kind='corrections'
            AND i.item_key>=x.ocr_id||'/' AND i.item_key<x.ocr_id||'0'
            AND instr(i.payload_json, '\"partial\"')>0)
      ''');
      for (final row in affected) {
        final key = row['id'] as String;
        db.db.execute('DELETE FROM fts_book_status WHERE book_key=?', [key]);
        semantics.discardDeletedBook(key);
      }
      if (version != '3') {
        db.setMeta('fts_sources_version', ftsSourcesVersion);
        return;
      }
    }
    if (version == '3' || version == '1' || version == '2') {
      // FB2 was formerly excluded. Retry any empty status left by an older
      // indexer once without rescheduling valid EPUB and PDF indexes.
      db.db.execute("""
        DELETE FROM fts_book_status WHERE passage_count=0 AND book_key IN (
          SELECT book_key FROM books WHERE lower(format) IN ('fb2','fb2.zip')
        )
      """);
      if (version == '3') {
        db.setMeta('fts_sources_version', ftsSourcesVersion);
        return;
      }
    }
    if (version == '1' || version == '2') {
      // Old indexes did not record empty physical pages at all.
      db.db.execute("""
        DELETE FROM fts_book_status WHERE book_key IN (
          SELECT id FROM fts_sources WHERE kind='passage' AND format='pdf'
        )
      """);
      if (version == '1') {
        // Only old partial/failed EPUBs need another scan. Their existing
        // ranges remain addressable by _remove when the first batch arrives.
        db.db.execute('''
        DELETE FROM fts_book_status WHERE EXISTS (
          SELECT 1 FROM fts_sources x WHERE x.kind='passage'
            AND x.id=fts_book_status.book_key AND x.format='epub'
            AND (x.limited=1 OR fts_book_status.passage_count=0)
        )
      ''');
      }
      db.setMeta('fts_sources_version', ftsSourcesVersion);
      return;
    }
    db.db.execute('BEGIN IMMEDIATE');
    try {
      db.db.execute('''
        DELETE FROM fts_passages;
        DELETE FROM fts_book_status;
        DELETE FROM fts_sources;
      ''');
      _queueAllMetadata();
      db.setMeta('fts_sources_version', ftsSourcesVersion);
      db.db.execute('COMMIT');
    } catch (_) {
      db.db.execute('ROLLBACK');
      rethrow;
    }
  }

  void _queueAllMetadata() {
    db.db.execute('''
        INSERT OR IGNORE INTO fts_dirty SELECT 'book',book_key FROM books;
        INSERT OR IGNORE INTO fts_dirty SELECT 'note',note_key FROM notes;
        INSERT OR IGNORE INTO fts_dirty SELECT 'ai_session',session_id FROM ai_sessions;
    ''');
  }

  static const _insert = '''
    INSERT INTO fts_passages (
      entity_type, entity_key, book_key, title_raw, chapter_raw,
      locator, body_raw, section_index, section_total, search_title, search_body
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  ''';

  void _remove(String kind, String id) {
    final rows = db.db.select(
        'SELECT first_row,last_row FROM fts_sources WHERE kind=? AND id=?',
        [kind, id]);
    if (rows.isEmpty) return;
    final row = rows.first;
    // Other books or notes can be committed between two passage batches.
    db.db.execute('''DELETE FROM fts_passages WHERE rowid BETWEEN ? AND ?
      AND entity_type=? AND CASE WHEN ?='passage' THEN book_key ELSE entity_key END=?
    ''', [row['first_row'], row['last_row'], kind, kind, id]);
    db.db.execute('DELETE FROM fts_sources WHERE kind=? AND id=?', [kind, id]);
    if (kind == 'passage') {
      db.db.execute('DELETE FROM fts_book_status WHERE book_key=?', [id]);
    }
  }

  bool get _dirty => db.db.select('SELECT 1 FROM fts_dirty LIMIT 1').isNotEmpty;
  Future<void>? _metadata;
  Future<void> syncMetadataIndex() {
    if (_closed || !_dirty) return Future.value();
    return _metadata ??= _syncMetadata().whenComplete(() => _metadata = null);
  }

  Future<void> _syncMetadata() async {
    while (!_closed && _dirty) {
      await db.writeTxn(() {
        final rows = db.db.select('SELECT kind,id FROM fts_dirty LIMIT 48');
        final stmt = db.db.prepare(_insert);
        try {
          for (final item in rows) {
            final kind = item['kind'] as String, id = item['id'] as String;
            _remove(kind, id);
            db.db.execute(
                'DELETE FROM fts_dirty WHERE kind=? AND id=?', [kind, id]);
            String key, title = '', chapter = '', locator = '', body;
            if (kind == 'book') {
              final book = db.db.select(
                  'SELECT title,author,description FROM books WHERE book_key=? AND is_deleted=0',
                  [id]).firstOrNull;
              if (book == null) {
                _remove('passage', id);
                semantics.discardDeletedBook(id);
                continue;
              }
              key = id;
              title = book['title'];
              chapter = book['author'];
              body = _bookDescription(title, chapter, book['description']);
            } else if (kind == 'note') {
              final note = db.db.select(
                  'SELECT book_key,cfi,chapter,content,reader_note FROM notes WHERE note_key=? AND is_deleted=0',
                  [id]).firstOrNull;
              if (note == null) continue;
              key = note['book_key'];
              locator = note['cfi'];
              chapter = note['chapter'];
              body = [note['content'], note['reader_note'] ?? '']
                  .join('\n')
                  .trim();
              if (body.isEmpty && chapter.isEmpty) continue;
            } else {
              final session = db.db.select(
                  'SELECT book_key,title,payload_json FROM ai_sessions WHERE session_id=? AND is_deleted=0',
                  [id]).firstOrNull;
              if (session == null) continue;
              key = session['book_key'] ?? '';
              title = session['title'];
              locator = id;
              body = _visibleChat(title, session['payload_json']);
            }
            stmt.execute([
              kind,
              id,
              key,
              title,
              chapter,
              locator,
              body,
              0,
              1,
              tokenizeForFts('$title $chapter'),
              tokenizeForFts(body)
            ]);
            final rowid = db.db.lastInsertRowId;
            db.db.execute(
                'INSERT INTO fts_sources(kind,id,first_row,last_row) VALUES(?,?,?,?)',
                [kind, id, rowid, rowid]);
          }
        } finally {
          stmt.dispose();
        }
      });
      if (_dirty) await Future<void>.delayed(Duration.zero);
    }
  }

  static const _formats = BookTextExtractor.formatsSql;
  static const _eligible =
      "b.is_deleted=0 AND $_formats AND COALESCE(b.file_sha256,'')!=''";
  final _running = <String, Future<int>>{};
  bool _closed = false;
  Future<Map<String, dynamic>>? _library;
  bool _forcing = false;
  String? _buildingBook;
  bool _error = false;
  late final _keywordTask = IndexTask(db, 'keywords');
  late final _coveragePages = PdfCoverage(db);
  bool _selectedBuild = false;

  Future<void> close() async {
    _closed = true;
    await semantics.close();
    await _metadata;
    await _library;
    await Future.wait(_running.values);
  }

  // One batch in flight. Ack only after SQLite has committed it, so a long
  // book never builds a second full copy of the text in either isolate.
  static Future<_PassageBatch> _produce(
          String path, String format, PdfReadingText pdf, SendPort send) =>
      Isolate.run(() async {
        final batch = <List<Object>>[];
        final gaps = format == 'pdf' ? _PdfGaps() : null;
        var limited = false, chars = 0;
        String? failure;
        await for (final p in BookTextExtractor.passages(
          filePath: path,
          format: format,
          pdfText: pdf,
          onLimit: () => limited = true,
          onError: (reason) => failure = reason,
          onPdfGap: gaps?.add,
        )) {
          chars += p.body.length;
          batch.add([
            p.chapter,
            p.locator,
            p.body,
            p.sectionIndex,
            p.sectionTotal,
            '',
            tokenizeForFts(p.body),
            p.continuesPrevious
          ]);
          if (batch.length == 48) {
            final ack = ReceivePort();
            send.send((
              rows: batch,
              limited: false,
              gaps: null,
              failure: null,
              next: ack.sendPort
            ));
            if (await ack.first != true) break;
            batch.clear();
          }
        }
        return (
          rows: batch,
          limited: limited || failure != null && chars > 0,
          gaps: gaps,
          failure: failure,
          next: null
        );
      });

  Future<int> indexBookIfNeeded(String bookKey, {bool force = false}) {
    if (_closed) return Future.value(0);
    return _running.putIfAbsent(
        bookKey,
        () => _index(bookKey, force).whenComplete(() {
              _running.remove(bookKey);
            }));
  }

  Future<int> _index(String bookKey, bool force) async {
    if (!force) {
      final current = db.db.select(
          'SELECT passage_count FROM fts_current JOIN fts_boundaries USING(book_key) WHERE book_key=?',
          [bookKey]).firstOrNull;
      if (current != null) return current['passage_count'];
    }
    final row = db.db.select('''
      SELECT b.title,lower(b.format) AS format,b.file_sha256,b.file_md5,bl.rel_path
      FROM books b JOIN blobs bl ON bl.sha256=b.file_sha256
      WHERE b.book_key=? AND $_eligible
    ''', [bookKey]).firstOrNull;
    if (row == null) return 0;
    final sha = row['file_sha256'] as String, format = row['format'] as String;
    final md5 = row['file_md5'] as String?;
    final pdf =
        format == 'pdf' ? PdfReadingText.read(db, bookKey, sha, md5) : null;
    final inbox = ReceivePort();
    final work = _produce(blobStore.absolutePath(row['rel_path']), format,
        pdf ?? const PdfReadingText(), inbox.sendPort);
    final done = work.then<void>(inbox.sendPort.send,
        onError: (Object _) => inbox.sendPort.send((
              rows: <List<Object>>[],
              limited: false,
              gaps: null,
              failure: format == 'pdf' ? 'pdf' : 'read',
              next: null
            )));
    int? first, last;
    var count = 0;
    final continuations = <int>[];
    final chapterStarts = <int, int>{};
    try {
      await for (final message in inbox) {
        final batch = message as _PassageBatch;
        var current = false;
        try {
          current = await db.writeTxn(() {
            if (db.db.select('''
              SELECT 1 FROM books WHERE book_key=? AND is_deleted=0
              AND file_sha256=? AND lower(format)=? AND file_md5 IS ?
            ''', [bookKey, sha, format, md5]).isEmpty) return false;
            if (count == 0 || batch.failure != null && !batch.limited) {
              _remove('passage', bookKey);
              count = 0;
              first = last = null;
              chapterStarts.clear();
            }
            final stmt = db.db.prepare(_insert);
            try {
              for (final passage in batch.rows) {
                if (passage.removeLast() == true) continuations.add(count);
                final chapter = passage[0] as String;
                final section = passage[3] as int;
                final long = chapter.length > 256;
                if (long && chapterStarts.containsKey(section)) {
                  passage[0] = chapterPreview(chapter);
                }
                stmt.execute([
                  'passage',
                  '$bookKey#${count++}',
                  bookKey,
                  row['title'],
                  ...passage
                ]);
                last = db.db.lastInsertRowId;
                first ??= last;
                if (long) chapterStarts[section] ??= last!;
              }
            } finally {
              stmt.dispose();
            }
            db.db.execute('''
              INSERT OR REPLACE INTO fts_sources(kind,id,first_row,last_row,format,md5,ocr_id,revision,limited)
              VALUES('passage',?,?,?,?,?,?,?,?)
            ''', [
              bookKey,
              first,
              last,
              format,
              md5,
              pdf?.id,
              pdf?.revision,
              batch.limited ? 1 : 0
            ]);
            // Ranges remain private until the final batch is committed.
            if (batch.next == null) {
              if (pdf != null && !pdf.current(db, bookKey, sha, md5))
                return false;
              db.db.execute('''
                INSERT OR REPLACE INTO fts_book_status(book_key,file_sha256,passage_count,indexed_at_ms)
                VALUES(?,?,?,?)
              ''',
                  [bookKey, sha, count, DateTime.now().millisecondsSinceEpoch]);
              db.db.execute(
                  'INSERT OR REPLACE INTO fts_boundaries VALUES (?,?)',
                  [bookKey, jsonEncode(continuations)]);
              for (final entry in chapterStarts.entries) {
                db.db.execute('INSERT INTO fts_chapter_starts VALUES(?,?,?)',
                    [bookKey, entry.key, entry.value]);
              }
              if (batch.failure case final reason?) {
                db.db.execute(
                    'INSERT INTO fts_extraction_errors(book_key,reason) VALUES(?,?)',
                    [bookKey, reason]);
              }
              final gaps = batch.gaps;
              if (gaps != null && gaps.pages > 0) {
                db.db.execute('''
                  INSERT INTO fts_pdf_coverage(book_key,total_pages,gap_pages,ranges_json) VALUES(?,?,?,?)
                ''',
                    [bookKey, gaps.total, gaps.pages, jsonEncode(gaps.ranges)]);
              }
            }
            return true;
          });
        } finally {
          batch.next?.send(current && !_closed);
        }
        if (!current || _closed) return 0;
        if (batch.next == null) return count;
      }
      return 0;
    } finally {
      inbox.close();
      await done;
    }
  }

  // Newly written metadata remains directly searchable before the next
  // explicit indexing pass. Both paths use the same visible text. No raw
  // conversation payload, hidden thoughts, or tool events can match.
  static String _visibleChat(String title, String payload) {
    try {
      return [
        title,
        ...ConversationCodec.searchableText(
            jsonDecode(payload) as Map<String, dynamic>),
      ].join('\n');
    } on Object {
      return title;
    }
  }

  static String _bookDescription(
      String title, String author, String? description) {
    final text = [if (author.isNotEmpty) '作者：$author', description ?? '']
        .join(' ')
        .trim();
    return text.isEmpty ? title : text;
  }

  // Read only rows marked as changed. Do not copy all chats into memory
  // while a reader is typing. The regular FTS query excludes these rows.
  static void _recent(Database db, String scope, String? bookKey, String query,
      String expression, _Results results) {
    final terms = RegExp(r'"([^"]+)"(\*?)')
        .allMatches(expression)
        .map((m) => ' ${m[1]}${m[2] == '*' ? '' : ' '}')
        .toList();
    bool matches(String text) {
      final tokens = ' ${tokenizeForFts(text)} ';
      if (terms.isEmpty)
        return text.toLowerCase().contains(query.toLowerCase());
      return expression.contains(' OR ')
          ? terms.any(tokens.contains)
          : terms.every(tokens.contains);
    }

    const notes = {'notes', 'reader_notes', 'annotations'};
    for (final (kind, table, id, fields) in [
      if (scope == 'all' || scope == 'books')
        ('book', 'books', 'book_key', 'v.author,v.description'),
      if (scope == 'all' || notes.contains(scope))
        (
          'note',
          'notes',
          'note_key',
          'v.content,v.reader_note,v.chapter,v.cfi'
        ),
    ]) {
      final filter = switch (scope) {
        'annotations' => " AND v.type IN ('highlight','underline','bookmark')",
        'reader_notes' =>
          " AND (v.type IN ('highlight','underline','bookmark') OR v.type GLOB 'thought:v1:user:*' OR v.type GLOB 'thought:v1:me:*')",
        _ => ''
      };
      final scoped = bookKey != null && bookKey.isNotEmpty;
      final stmt = db.prepare('''
        SELECT d.id,v.book_key,b.title,b.format,b.cover_sha256,bl.sha256,$fields
        FROM fts_dirty d JOIN $table v ON d.id=v.$id
        LEFT JOIN books b ON v.book_key=b.book_key
        LEFT JOIN blobs bl ON b.file_sha256=bl.sha256
        WHERE d.kind=? AND v.is_deleted=0
        AND b.is_deleted=0
        $filter ${scoped ? 'AND v.book_key=?' : ''}
        ORDER BY d.id
      ''');
      try {
        final rows = stmt.selectCursor([kind, if (scoped) bookKey]);
        while (rows.moveNext()) {
          final row = rows.current;
          final title = row['title'] as String? ?? '全局伴读';
          final (searchTitle, chapter, locator, body) = switch (kind) {
            'book' => (
                title,
                row['author'] as String,
                '',
                _bookDescription(title, row['author'], row['description'])
              ),
            _ => (
                '',
                row['chapter'] as String,
                row['cfi'] as String,
                [row['content'], row['reader_note'] ?? ''].join('\n').trim()
              ),
          };
          if (!matches('$searchTitle $chapter $body') ||
              !results.include(row['book_key'])) continue;
          final snippet = extractSnippet(body.isEmpty ? chapter : body, query);
          results.hits.add(SearchHit(
            entityType: kind,
            entityKey: row['id'],
            bookKey: row['book_key'] ?? '',
            title: title,
            chapter: chapter,
            locator: locator,
            snippetPre: snippet.pre,
            snippetMatch: snippet.match,
            snippetPost: snippet.post,
            sectionIndex: 0,
            sectionTotal: 1,
            rank: 0,
            fileSha256: row['sha256'],
            coverSha256: kind == 'book' ? row['cover_sha256'] : null,
            format: row['format'],
            preview: body.length <= 1600 ? body : _preview(body, query),
          ));
        }
      } finally {
        stmt.dispose();
      }
    }
  }

  // The settings page requests this list only on expansion. Search results
  // never transmit the rest of the library's filenames or titles.
  List<Map<String, Object?>> pendingBooks() => [
        for (final r in db.db.select('''
      SELECT b.book_key,b.title,b.file_sha256,c.state
      FROM (${_coverage(false)}) c JOIN books b ON b.book_key=c.book_key
      WHERE c.state IN ('missing','stale') OR c.boundary_gap=1 ORDER BY c.state DESC,b.title,b.book_key
    '''))
          {
            'bookKey': r['book_key'],
            'title': r['title'],
            'fileSha256': r['file_sha256'],
            'state': r['state']
          }
      ];

  bool get building => _library != null || _running.isNotEmpty;

  // Return immediately for a browser request. Waiters and shutdown share
  // the same scan, so disconnecting or changing pages cannot duplicate it.
  void startBuild(
      {bool force = false, String? bookKey, Map<String, String>? selection}) {
    unawaited(
        reindexLibrary(force: force, bookKey: bookKey, selection: selection)
            .then<void>((_) {}, onError: (Object _) {
      _error = true;
    }));
  }

  Future<Map<String, dynamic>> reindexLibrary(
      {bool force = false,
      String? bookKey,
      bool Function()? active,
      Map<String, String>? selection}) async {
    if (_library != null) {
      if (!_selectedBuild &&
          selection == null &&
          (_buildingBook == null || _buildingBook == bookKey) &&
          (!force || _forcing)) {
        final report = await _library!;
        return {...report, ...getStatus()};
      }
      await _library;
      if (_closed || active?.call() == false) return getStatus();
      return reindexLibrary(
          force: force, bookKey: bookKey, selection: selection, active: active);
    }
    _forcing = force;
    _selectedBuild = selection != null;
    _buildingBook = bookKey;
    _error = false;
    _keywordTask.start();
    final report = await (_library = _scan(force, bookKey, selection, active)
        .whenComplete(_keywordTask.finish)
        .whenComplete(() => _library = null));
    return {...report, ...getStatus()};
  }

  // Check an entire selection before starting. Never use a changed edition
  // just because it has the same book key as a row in a previous browser tab.
  bool selectionCurrent(Map<String, String> selection) {
    final available = db.db.select('''
      SELECT b.book_key,b.file_sha256 FROM books b
      JOIN blobs bl ON bl.sha256=b.file_sha256 WHERE $_eligible
    ''');
    return available
            .where((r) => selection[r['book_key']] == r['file_sha256'])
            .length ==
        selection.length;
  }

  Future<Map<String, dynamic>> _scan(bool force, String? bookKey,
      Map<String, String>? selection, bool Function()? active) async {
    final books = db.db.select('''
      SELECT b.book_key,b.file_sha256,e.reason FROM books b
      JOIN blobs bl ON bl.sha256=b.file_sha256
      LEFT JOIN fts_current s ON s.book_key=b.book_key
      LEFT JOIN fts_extraction_errors e ON e.book_key=s.book_key
      WHERE $_eligible ${bookKey == null ? '' : 'AND b.book_key=?'}
      AND (? OR s.book_key IS NULL OR NOT EXISTS (SELECT 1 FROM fts_boundaries z WHERE z.book_key=b.book_key) OR (? AND e.reason IS NOT NULL))
    ''', [
      if (bookKey != null) bookKey,
      force ? 1 : 0,
      selection != null || bookKey != null ? 1 : 0
    ]);
    var processed = 0, readable = 0, passages = 0;
    for (final b in books) {
      if (_closed || active?.call() == false) break;
      final key = b['book_key'] as String, sha = b['file_sha256'] as String;
      if (selection != null && selection[key] != sha) continue;
      try {
        if (db.getBook(key)?.fileSha256 != sha) {
          _keywordTask.fail(key, sha, '原件已变化，请刷新后重试。');
          continue;
        }
        final count =
            await indexBookIfNeeded(key, force: force || b['reason'] != null);
        passages += count;
        if (count > 0) readable++;
        processed++;
        final row = db.db.select('''
          SELECT s.limited,e.reason FROM fts_current s
          LEFT JOIN fts_extraction_errors e ON e.book_key=s.book_key
          WHERE s.book_key=? AND s.file_sha256=?
        ''', [key, sha]).firstOrNull;
        if (row == null) {
          _keywordTask.fail(key, sha, '索引期间原件或文字已变化，请刷新后重试。');
        } else if (row['reason'] != null) {
          _keywordTask.fail(key, sha, _extractionReason(row['reason']));
        } else if (row['limited'] == 1) {
          _keywordTask.fail(key, sha, '提取受限，部分内容无法读取或超出上限。');
        } else if (count == 0) {
          _keywordTask.fail(key, sha, '没有提取到可用正文，请核对原件或 PDF 文字层。');
        }
      } catch (_) {
        _keywordTask.fail(key, sha, '索引写入失败，请检查原件与剩余空间后重试。');
        _error = true;
      }
    }
    if (bookKey == null && selection == null && active?.call() != false) {
      if (force && !_closed) await db.writeTxn(_queueAllMetadata);
      await syncMetadataIndex();
    }
    return {
      'booksProcessed': processed,
      'booksWithText': readable,
      'incompleteBooks': _keywordTask.failed,
      'passagesIndexed': passages
    };
  }

  static String _extractionReason(String code) => switch (code) {
        'unavailable' => '找不到原件，请补齐原件后再试。',
        'pdfLimit' => 'PDF 单页文字超出提取工具的输出容量。',
        'fb2Unavailable' => '本地 FB2 解析程序不可用，请检查服务端程序和可用资源。',
        'fb2Limit' => 'FB2 文档超出解压或 XML 解析容量。',
        'epubLimit' => '部分章节缺失或超出可安全解压的容量。',
        'kindle' => '无法转换 Kindle 原件，请检查文件是否有保护、损坏或超过转换工具的资源容量。',
        'format' => '无法解析原件，请检查文件是否完整、格式是否正确。',
        'pdf' => '无法提取 PDF 页文字，请检查原件、保护限制和服务器的 PDF 工具。',
        String s when s.startsWith('epubSections:') => _epubReason(s),
        _ => '无法读取原件，请检查文件和权限后重试。'
      };

  static String _epubReason(String code) {
    final parts = code.split(':');
    return [
      if (parts[1].isNotEmpty) '原书正文第 ${parts[1]} 节缺失或无法解析，未收录。',
      if (parts.length > 2 && parts[2].isNotEmpty)
        '原书正文第 ${parts[2]} 节超出单节安全解压容量，未收录。',
    ].join();
  }

  Map<String, dynamic> pdfGaps(int offset) {
    const limit = 5;
    final rows = _coveragePages.books().skip(offset).take(limit + 1).toList();
    return {'books': rows.take(limit).toList(), 'hasMore': rows.length > limit};
  }

  // Only the dedicated settings request includes titles, edition hashes,
  // task failures and page ranges. Ordinary searches keep aggregate counts.
  Map<String, dynamic> catalog({
    String? book,
    bool includeSemantic = true,
    bool includeComics = false,
  }) {
    final model = includeSemantic ? semantics.selected : null;
    final vectors = model == null ? null : semantics.bookStates(model, book);
    final gaps = {
      for (final item in _coveragePages.books(book: book)) item['bookKey']: item
    };
    final editions = <String, String?>{};
    final books = <Map<String, dynamic>>[];
    for (final r in db.db.select('''
      SELECT b.book_key,b.title,b.author,lower(b.format) AS format,
        b.file_sha256,c.state,c.passage_count,c.limited,c.reason,c.boundary_gap,c.indexed_at_ms
      FROM books b LEFT JOIN (${_coverage(book != null)}) c ON c.book_key=b.book_key
      WHERE b.is_deleted=0 ${includeComics ? '' : "AND lower(b.format)<>'cbz'"} ${book != null ? 'AND b.book_key=?1' : ''} ORDER BY b.title,b.book_key
    ''', [if (book != null) book])) {
      final key = r['book_key'] as String;
      editions[key] = r['file_sha256'] as String?;
      final format = r['format'] as String;
      final keyword = switch (r['state']) {
        null => 'unsupported',
        'current' when r['limited'] == 1 => 'limited',
        'current' when r['reason'] != null => 'failed',
        'current' when r['passage_count'] == 0 => 'empty',
        _ => r['state'] as String
      };
      final state = vectors?[key];
      final semantic = switch (keyword) {
        'unsupported' || 'unavailable' => keyword,
        _ => state?.state ?? 'missing'
      };
      books.add({
        'bookKey': key,
        'title': r['title'],
        'author': r['author'],
        'format': format,
        'fileSha256': editions[key],
        'keywords': keyword,
        'passages': r['passage_count'] ?? 0,
        if (r['boundary_gap'] == 1) 'boundaryGaps': true,
        if (r['indexed_at_ms'] != null) 'indexedAtMs': r['indexed_at_ms'],
        if (r['reason'] != null) 'reason': _extractionReason(r['reason']),
        if (model != null) 'semantic': semantic,
        if (state != null && state.total > 0) ...{
          'done': state.done,
          'total': state.total
        },
        if (gaps[key] case final gap?) ...{
          'gapPages': gap['gapPages'],
          'ranges': gap['ranges']
        }
      });
    }
    return {
      'selected': model?.key ?? 'off',
      'books': books,
      if (book == null)
        'tasks': [
          if (_keywordTask.report(editions) case final report?) report,
          if (model != null)
            if (semantics.taskFor(model).report(editions) case final report?)
              report,
        ]
    };
  }

  // A completed scan can have no text or only partial coverage. Either way
  // its source is current and it should not be retried on every schedule.
  static String _coverage(bool scoped) => '''
    SELECT b.book_key,
      CASE WHEN bl.sha256 IS NULL OR e.reason='unavailable' THEN 'unavailable'
           WHEN s.book_key IS NOT NULL THEN 'current'
           WHEN x.id IS NOT NULL THEN 'stale'
           ELSE 'missing' END AS state,
      s.passage_count,s.limited,s.indexed_at_ms,g.gap_pages,e.reason,
      CASE WHEN s.book_key IS NOT NULL AND NOT EXISTS (SELECT 1 FROM fts_boundaries z WHERE z.book_key=b.book_key) THEN 1 ELSE 0 END AS boundary_gap
    FROM books b LEFT JOIN blobs bl ON b.file_sha256=bl.sha256
    LEFT JOIN fts_sources x ON x.kind='passage' AND x.id=b.book_key
    LEFT JOIN (SELECT book_key,passage_count,limited,indexed_at_ms FROM fts_current
      ${scoped ? 'WHERE book_key=?1' : ''}) s ON s.book_key=b.book_key
    LEFT JOIN fts_pdf_coverage g ON g.book_key=s.book_key
    LEFT JOIN fts_extraction_errors e ON e.book_key=s.book_key
    WHERE b.is_deleted=0 AND $_formats ${scoped ? 'AND b.book_key=?1' : ''}
  ''';

  Map<String, String> bookStatuses() => {
        for (final r in db.db.select('''
          SELECT book_key,state FROM (${_coverage(false)}) WHERE state!='unavailable'
        ''')) r['book_key'] as String: r['state'] as String
      };

  Map<String, dynamic> getStatus({String? bookKey}) {
    final scoped = bookKey != null && bookKey.isNotEmpty;
    final row = db.db.select('''
      SELECT COUNT(*) AS total,COALESCE(SUM(boundary_gap),0) AS boundary_gaps,
        COUNT(*) FILTER(WHERE passage_count>0) AS ready,
        COUNT(*) FILTER(WHERE passage_count=0 AND limited=0 AND reason IS NULL) AS empty,
        COUNT(*) FILTER(WHERE state='unavailable' OR passage_count=0) AS failed,
        COUNT(*) FILTER(WHERE state='current' AND limited=0 AND reason IS NOT NULL) AS extraction_errors,
        COUNT(*) FILTER(WHERE state='unavailable') AS unavailable,
        COUNT(*) FILTER(WHERE state='stale') AS stale,
        COUNT(*) FILTER(WHERE state='missing') AS missing,
        SUM(limited) AS limited,SUM(passage_count) AS passages,MAX(indexed_at_ms) AS stamp,
        COUNT(gap_pages) AS pdf_books, SUM(gap_pages) AS pdf_pages
      FROM (${_coverage(scoped)})
    ''', [if (scoped) bookKey]).single;
    final reviewed = row['pdf_books'] == 0
        ? (books: 0, pages: 0)
        : _coveragePages.reviewed(scoped ? bookKey : null);
    return {
      'totalBooks': row['total'],
      'unsupportedBooks': db.db.select(
          'SELECT count(*) n FROM books b WHERE b.is_deleted=0 AND NOT ($_formats) ${scoped ? 'AND b.book_key=?' : ''}',
          [if (scoped) bookKey]).single['n'],
      'indexedBooks': row['ready'],
      'failedBooks': row['failed'],
      'extractionFailedBooks': row['extraction_errors'],
      'emptyBooks': row['empty'],
      'unavailableBooks': row['unavailable'],
      'staleBooks': row['stale'],
      'unindexedBooks': row['missing'],
      'boundaryGapBooks': row['boundary_gaps'],
      'pendingBooks': row['stale'] + row['missing'] + row['boundary_gaps'],
      'limitedBooks': row['limited'] ?? 0,
      'pdfGapBooks': row['pdf_books'] - reviewed.books,
      'pdfGapPages': (row['pdf_pages'] ?? 0) - reviewed.pages,
      'totalPassages': row['passages'] ?? 0,
      'lastIndexedAtMs': row['stamp'] ?? 0,
      'indexing': _library != null || _running.isNotEmpty || _metadata != null,
      'metadataPending': _dirty,
      'indexError': _error && (!scoped || _keywordTask.failedFor(bookKey)),
    };
  }

  /// Tell the assistant which parts of an authorized search it cannot cover.
  /// A lack of usable evidence must never be treated as a negative finding.
  String? passageNotice({String? bookKey, bool includeSemantic = false}) {
    final status = getStatus(bookKey: bookKey);
    // An EPUB can have complete vectors without a keyword index. Do not
    // describe its text as missing in a combined or semantic-only query.
    if (includeSemantic && status['pendingBooks'] > 0) {
      final selected = semantics.selected;
      if (selected != null) {
        final states = bookKey == null
            ? bookStatuses()
            : {bookKey: status['unindexedBooks'] > 0 ? 'missing' : 'stale'};
        for (final entry in semantics.bookStates(selected, bookKey).entries) {
          if (entry.value.state != 'current') continue;
          final state = states[entry.key];
          if (state == 'missing') status['unindexedBooks']--;
          if (state == 'stale' && status['staleBooks'] > 0)
            status['staleBooks']--;
        }
        status['pendingBooks'] = status['staleBooks'] +
            status['unindexedBooks'] +
            status['boundaryGapBooks'];
      }
    }
    final reasons = <String>[
      if (status['unsupportedBooks'] > 0)
        "${status['unsupportedBooks']} 本格式不支持正文索引",
      if (status['totalBooks'] == 0) '没有可检索的原件',
      if (status['unindexedBooks'] > 0) '${status['unindexedBooks']} 本尚未建立正文索引',
      if (status['boundaryGapBooks'] > 0)
        "${status['boundaryGapBooks']} 本旧索引可能漏掉长文或跨段内容，请更新后核对",
      if (status['staleBooks'] > 0) '${status['staleBooks']} 本正文索引已过期',
      if (status['unavailableBooks'] > 0)
        '${status['unavailableBooks']} 本原件不可用',
      if (status['emptyBooks'] > 0) '${status['emptyBooks']} 本未提取到正文',
      if (status['extractionFailedBooks'] > 0)
        '${status['extractionFailedBooks']} 本正文提取失败',
      if (status['limitedBooks'] > 0) '${status['limitedBooks']} 本仅部分收录',
      if (status['pdfGapPages'] > 0) '${status['pdfGapPages']} 页 PDF 文字缺失或较少',
    ];
    if (reasons.isEmpty) return null;
    final update =
        status['pendingBooks'] > 0 ? '可请读者在索引管理中手动更新，或等待已安排的定时任务。' : '';
    return '${reasons.join('，')}。检索结果不能证明未覆盖部分没有相关内容。'
        '${update}可在已有授权范围内直接核对指定页面、章节或读者提供的选文。';
  }

  /// OCR writes do not advance the library sync sequence. Check PDF hits
  /// returned by the ranking isolate against the current source, once per book.
  bool pdfHitsCurrent(List<SearchHit> hits) {
    final checked = <String>{};
    for (final hit in hits) {
      if (hit.pdfRevision == null || !checked.add(hit.bookKey)) continue;
      if (db.db.select('''
        SELECT 1 FROM fts_current
        WHERE book_key=? AND file_sha256=? AND revision=?
      ''', [hit.bookKey, hit.fileSha256, hit.pdfRevision]).isEmpty)
        return false;
    }
    return true;
  }

  List<SearchHit> search(
          {required String query,
          String scope = 'all',
          String? bookKey,
          double? maxProgressRatio,
          bool relaxed = false,
          int limit = 40}) =>
      _search(db.db,
              query: query,
              scope: scope,
              bookKey: bookKey,
              limit: limit,
              relaxed: relaxed,
              maxProgressRatio: maxProgressRatio)
          .hits;

  static Future<List<SearchHit>> searchPage(String path,
          {required String query,
          required String scope,
          String? bookKey,
          bool exact = false,
          required int offset,
          required int limit}) async =>
      (await page(path,
              query: query,
              scope: scope,
              bookKey: bookKey,
              exact: exact,
              offset: offset,
              limit: limit + 1))
          .hits;

  static Future<PassagePage> page(String path,
          {required String query,
          required String scope,
          String? bookKey,
          bool exact = false,
          bool relaxed = false,
          required int offset,
          required int? limit,
          Future<void>? abort,
          List<SemanticHit>? semantic}) =>
      searchRead(
          path,
          abort,
          (connection) => _search(connection,
              semantic: semantic == null
                  ? null
                  : _resolveSemanticHits(connection, semantic),
              query: query,
              scope: scope,
              bookKey: bookKey,
              exact: exact,
              relaxed: relaxed,
              offset: offset,
              limit: limit));

  static String _preview(String raw, String query) {
    final snippet = extractSnippet(raw, query, radius: 700);
    return '${snippet.pre}${snippet.match}${snippet.post}';
  }

  static PassagePage _search(Database db,
      {required String query,
      required String scope,
      String? bookKey,
      double? maxProgressRatio,
      bool relaxed = false,
      bool exact = false,
      required int? limit,
      int offset = 0,
      List<SearchHit>? semantic}) {
    final results = _Results(offset, limit, mixed: semantic != null);
    if (query.trim().isEmpty) return results.page();
    if (exact && scope == 'passages') {
      _literal(db, results, query, bookKey);
      return results.page();
    }
    if (scope == 'ai' || scope == 'all') _chats(db, results, query, bookKey);
    if (scope == 'ai') return results.page();
    final expression = buildFtsMatchQuery(query, relaxed: relaxed);
    if (scope != 'passages')
      _recent(db, scope, bookKey, query, expression, results);
    final notes = switch (scope) {
      'annotations' => " AND n.type IN ('highlight','underline','bookmark')",
      'reader_notes' =>
        " AND (n.type IN ('highlight','underline','bookmark') OR n.type GLOB 'thought:v1:user:*' OR n.type GLOB 'thought:v1:me:*')",
      _ => '',
    };
    final scoped = bookKey != null && bookKey.isNotEmpty;
    final filter = switch (scope) {
      'books' => "p.entity_type='book'",
      'passages' => "p.entity_type='passage'",
      'annotations' || 'reader_notes' || 'notes' => """
        p.entity_type='note' AND EXISTS (SELECT 1 FROM notes n WHERE n.note_key=p.entity_key
        AND n.book_key=p.book_key AND n.is_deleted=0 $notes)""",
      _ => "p.entity_type!='ai_session'",
    };
    final useFts = expression.isNotEmpty;
    final score =
        useFts ? 'bm25(fts_passages,0,0,0,0,0,0,0,0,0,2.0,1.0)' : '0.0';
    // Give FTS5 rowid bounds as well as a book predicate. A common term
    // otherwise visits the whole library even when the caller names a book.
    final bounds = useFts && scoped && scope == 'passages'
        ? db.select(
            'SELECT first_row,last_row FROM fts_current WHERE book_key=?',
            [bookKey]).firstOrNull
        : null;
    final stmt = db.prepare("""
      SELECT p.rowid,p.entity_type,p.entity_key,p.book_key,p.section_index,p.section_total,
             ${useFts ? '' : '$_detailFields,'}$score score
      $_searchFrom
      WHERE ${useFts ? 'fts_passages MATCH ?' : "p.entity_type!='passage'"} AND $filter
        AND CASE WHEN p.entity_type='passage' THEN s.book_key IS NOT NULL
            ELSE NOT EXISTS (SELECT 1 FROM fts_dirty d WHERE d.kind=p.entity_type AND d.id=p.entity_key) END
        ${scoped ? 'AND p.book_key=?' : ''}
        ${bounds == null ? '' : 'AND p.rowid BETWEEN ? AND ?'}
      ORDER BY score,p.rowid
    """);
    final indexed = <String, int>{};
    final seen = <String>{};
    final details = db.prepare("""
      SELECT p.entity_type,p.entity_key,p.book_key,p.section_index,p.section_total,$_detailFields
      $_searchFrom WHERE p.rowid=?
    """);
    SearchHit read(_Word word) => _keywordHit(
        db, details.select([word.row]).single, query, word.score, word.bridge);
    try {
      try {
        final rows = stmt.selectCursor([
          if (useFts) expression,
          if (scoped) bookKey,
          if (bounds != null) ...[bounds['first_row'], bounds['last_row']]
        ]);
        while (rows.moveNext()) {
          final r = rows.current;
          final type = r['entity_type'] as String;
          final id = r['entity_key'] as String;
          final key = r['book_key'] as String;
          final isPassage = type == 'passage';
          if (isPassage) {
            if (maxProgressRatio != null &&
                r['section_index'] >
                    (maxProgressRatio * (r['section_total'] as int)).ceil())
              continue;
            if (seen.add(id)) indexed[key] = (indexed[key] ?? 0) + 1;
          }
          if (!useFts &&
              !'${type == 'book' ? r['title'] : ''} ${r['chapter_raw']} ${r['body_raw']}'
                  .toLowerCase()
                  .contains(query.toLowerCase())) continue;
          if (!results.include(key)) continue;
          final word =
              _Word(id, key, r['rowid'], (r['score'] as num).toDouble());
          if (results.words != null) {
            results.words!.add(word);
          } else {
            results.hits.add(useFts
                ? read(word)
                : _keywordHit(db, r, query, word.score, null));
          }
        }
      } finally {
        stmt.dispose();
      }
      if ((scope == 'all' || scope == 'passages') &&
          (!useFts || query.runes.length > 1)) {
        _literal(db, results, query, bookKey,
            exclude: seen,
            indexed: indexed,
            maxProgressRatio: maxProgressRatio,
            relaxedExpression: relaxed ? expression : null);
      }
      if (semantic != null) {
        final words = results.words!;
        final n = words.length;
        final order =
            _fusedOrder(n, (i) => words[i].id, (i) => read(words[i]), semantic);
        final merged = _Results(offset, limit);
        for (final i in order) {
          if (!merged.include(i < n ? words[i].book : semantic[i - n].bookKey))
            continue;
          merged.hits.add(i < n ? read(words[i]) : semantic[i - n]);
        }
        return PassagePage(merged.hits, merged.total, offset, merged.counts,
            keywordCounts: results.counts,
            ranking: _Ranking.of(order
                .map((i) => i < n ? words[i].id : semantic[i - n].entityKey)));
      }
      // BM25 uses the whole FTS table even for a single-book query. Changes
      // elsewhere can reorder the same hits without changing their counts.
      // The insertion-ordered set also contains the appended boundary matches.
      return results.page(ranking: relaxed ? _Ranking.of(seen) : null);
    } finally {
      details.dispose();
    }
  }

  static const _detailFields = """
    p.body_raw,p.chapter_raw,p.locator,b.title,b.format,bl.sha256,
    CASE WHEN p.entity_type='book' THEN b.cover_sha256 END cover,
    s.indexed_at_ms,s.revision
  """;
  static const _searchFrom = """
    FROM fts_passages p JOIN books b ON p.book_key=b.book_key AND b.is_deleted=0
      LEFT JOIN blobs bl ON b.file_sha256=bl.sha256
      LEFT JOIN fts_current s ON p.entity_type='passage' AND s.book_key=p.book_key
        AND p.rowid BETWEEN s.first_row AND s.last_row
  """;

  static SearchHit _keywordHit(
      Database db, Row r, String query, double score, _Bridge? bridge) {
    final type = r['entity_type'] as String;
    final key = r['book_key'] as String;
    final id = r['entity_key'] as String;
    final isPassage = type == 'passage';
    final chapter = r['chapter_raw'] as String;
    final body =
        bridge == null ? r['body_raw'] as String : bridge.preview(db, key);
    final snippet = bridge == null
        ? extractSnippet(body.isEmpty ? chapter : body, query)
        : (
            pre: bridge.pre,
            match: body.substring(bridge.start, bridge.end),
            post: bridge.post
          );
    final where = bridge != null
        ? (bridge.start, bridge.end)
        : isPassage && snippet.match.isNotEmpty
            ? _Phrase(snippet.match).matches(body).firstOrNull
            : null;
    final start = where?.$1 ?? 0;
    return SearchHit(
        entityType: type,
        entityKey: id,
        bookKey: key,
        title: r['title'],
        chapter: isPassage ? _chapter(db, key, r) : chapter,
        locator: r['locator'],
        fileSha256: r['sha256'],
        pdfRevision: r['revision'],
        coverSha256: r['cover'],
        format: bridge == null
            ? r['format']
            : (r['format'] as String).toLowerCase(),
        anchor: isPassage
            ? _anchor(id, start, (where?.$2 ?? 0) - start, r['indexed_at_ms'])
            : null,
        matchOffset: where?.$1,
        preview:
            isPassage || body.length <= 1600 ? body : _preview(body, query),
        snippetPre: snippet.pre,
        snippetMatch: snippet.match,
        snippetPost: snippet.post,
        sectionIndex: r['section_index'],
        sectionTotal: r['section_total'],
        rank: score);
  }
}
