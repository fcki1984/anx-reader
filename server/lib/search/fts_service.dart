import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:sqlite3/sqlite3.dart';

import '../db/cloud_database.dart';
import '../db/schema.dart' show ftsSourcesVersion;
import '../services/conversation_codec.dart';
import '../storage/blob_store.dart';
import '../storage/book_text_extractor.dart';
import '../storage/pdf_corrections.dart';
import 'index_task.dart';
import 'pdf_coverage.dart';
import 'semantic_index.dart';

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
  final String? pdfRevision;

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
  }

  late final semantics =
      SemanticIndex(db, blobStore, indexBookIfNeeded, () => building);

  Future<List<SearchHit>> searchSemantic(String query, String model,
      {String? book, int limit = 20, Future<void>? abort}) async {
    final results = await semantics.search(query, model,
        book: book, limit: limit, abort: abort);
    final hits = <SearchHit>[];
    final pdfBooks = <String, Row>{};
    for (final h in results) {
      if (h.format != 'pdf') {
        hits.add(_semanticHit(h));
        continue;
      }
      // A vector's ordinal counts chunks, not pages. Blank pages and pages
      // split into several chunks retain their original physical numbering.
      final source = pdfBooks[h.book] ?? db.db.select('''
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
          {int sectionIndex = 0, int sectionTotal = 1, String? pdfRevision}) =>
      SearchHit(
          entityType: 'passage',
          entityKey: 'semantic:${h.id}:${h.n}',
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
          sectionIndex: sectionIndex,
          sectionTotal: sectionTotal,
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

  /// Follow an authorized citation within this edition's published rows.
  /// PDF pages can have several chunks or none at all. Never jump across
  /// a blank physical page, or guess which of several EPUB hits was meant.
  SearchHit? adjacentPassage(String key, String locator, int direction,
      {String? model}) {
    if (locator.isEmpty || (direction != -1 && direction != 1)) return null;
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
        bookKey: key,
        fileSha256: source['file_sha256'],
        pdfRevision: source['revision'],
        format: source['format'],
        title: source['title'],
        chapter: row['chapter_raw'],
        locator: row['locator'],
        preview: text,
        snippetPre: '',
        snippetMatch: '',
        snippetPost: text,
        sectionIndex: row['section_index'],
        sectionTotal: row['section_total'],
        rank: 0);
  }

  /// Keep an explicitly selected edition separate from a library-wide search.
  Future<List<SearchHit>> searchBook(String book, String query,
      {String? model, Future<void>? abort}) async {
    final snapshot = currentPassageSource(book, semantic: model != null);
    if (snapshot == null) return [];
    final words = search(
        query: query,
        scope: 'passages',
        bookKey: book,
        relaxed: true,
        limit: model == null ? 5 : 10);
    if (model == null) return words;
    if (semantics.selected?.key != model)
      throw StateError('Local model unavailable');
    final ranked =
        await searchSemantic(query, model, book: book, limit: 10, abort: abort);
    if (snapshot != currentPassageSource(book, semantic: true)) return [];
    return fusePassages(words, ranked);
  }

  /// Called only when the reader explicitly selected the entire library.
  /// One query embedding searches all current editions, not one per book.
  Future<List<SearchHit>> searchLibrary(String query,
      {String? model, Future<void>? abort}) async {
    final words = search(
        query: query,
        scope: 'passages',
        relaxed: true,
        limit: model == null ? 5 : 10);
    if (model == null) return words;
    final ranked = await searchSemantic(query, model, limit: 10, abort: abort);
    return fusePassages(words, ranked);
  }

  /// Fuse by rank, without comparing incompatible BM25 and cosine scores.
  static List<SearchHit> fusePassages(
      List<SearchHit> words, List<SearchHit> ranked) {
    final scores = <String, double>{}, hits = <String, SearchHit>{};
    void add(SearchHit hit, int rank) {
      scores[hit.entityKey] = (scores[hit.entityKey] ?? 0) + 1 / (60 + rank);
      hits.putIfAbsent(hit.entityKey, () => hit);
    }

    for (final (i, word) in words.indexed) {
      add(word, i);
    }
    for (final (i, hit) in ranked.indexed) {
      // An FTS paragraph and a native-sized range have different boundaries.
      // Merge only if the excerpt identifies a single matching range.
      final same = words.where((w) =>
          _overlaps(w, hit) &&
          ranked.where((h) => _overlaps(w, h)).length == 1);
      add(same.length == 1 ? same.single : hit, i);
    }
    final ids = hits.keys.toList();
    final order = {for (final (i, id) in ids.indexed) id: i};
    ids.sort((a, b) {
      final c = scores[b]!.compareTo(scores[a]!);
      return c == 0 ? order[a]!.compareTo(order[b]!) : c;
    });
    return [for (final key in ids.take(5)) hits[key]!];
  }

  static bool _overlaps(SearchHit word, SearchHit hit) {
    if (word.bookKey != hit.bookKey ||
        word.fileSha256 != hit.fileSha256 ||
        word.pdfRevision != hit.pdfRevision) return false;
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
    r'[\u2E80-\u2EFF\u2F00-\u2FDF\u3040-\u30FF\u31F0-\u31FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF]',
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
    return orTerms.take(24).join(' OR ');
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

    if (idx < 0) {
      final clipped = compact.length > radius * 2
          ? '${compact.substring(0, radius * 2)}…'
          : compact;
      return (pre: clipped, match: '', post: '');
    }

    final start = math.max(0, idx - radius);
    final end = math.min(compact.length, idx + matchLen + radius);
    final pre = (start > 0 ? '…' : '') + compact.substring(start, idx);
    final hit = compact.substring(idx, idx + matchLen);
    final post = compact.substring(idx + matchLen, end) +
        (end < compact.length ? '…' : '');
    return (pre: pre, match: hit, post: post);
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
              if (body.isEmpty) continue;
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

  static const _formats =
      "lower(b.format) IN ('pdf','epub','fb2','fb2.zip','mobi','azw3','txt','md','markdown')";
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
            tokenizeForFts(p.body)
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
        if (!const {'epub', 'fb2', 'fb2.zip', 'mobi', 'azw3'}
            .contains(format)) {
          limited = limited || chars >= BookTextExtractor.maxTotalChars;
        }
        return (
          rows: batch,
          limited: limited || failure != null && chars > 0,
          gaps: gaps,
          failure: limited ? null : failure,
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
          'SELECT passage_count FROM fts_current WHERE book_key=?',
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
            }
            final stmt = db.db.prepare(_insert);
            try {
              for (final passage in batch.rows) {
                stmt.execute([
                  'passage',
                  '$bookKey#${count++}',
                  bookKey,
                  row['title'],
                  ...passage
                ]);
                last = db.db.lastInsertRowId;
                first ??= last;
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
  static (List<SearchHit>, int) _recent(Database db, String scope,
      String? bookKey, String query, String expression, int offset, int limit) {
    final terms = RegExp(r'"([^"]+)"(\*?)')
        .allMatches(expression)
        .map((m) => ' ${m[1]}${m[2] == '*' ? '' : ' '}')
        .toList();
    bool matches(String text) {
      final tokens = ' ${tokenizeForFts(text)} ';
      return expression.contains(' OR ')
          ? terms.any(tokens.contains)
          : terms.every(tokens.contains);
    }

    const notes = {'notes', 'reader_notes', 'annotations'};
    final result = <SearchHit>[];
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
      if (scope == 'all' || scope == 'ai')
        (
          'ai_session',
          'ai_sessions',
          'session_id',
          'v.title AS chat_title,v.payload_json'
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
        AND (b.is_deleted=0 ${kind == 'ai_session' ? "OR COALESCE(v.book_key,'')=''" : ''})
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
            'note' => (
                '',
                row['chapter'] as String,
                row['cfi'] as String,
                [row['content'], row['reader_note'] ?? ''].join('\n').trim()
              ),
            _ => (
                row['chat_title'] as String,
                '',
                row['id'] as String,
                _visibleChat(row['chat_title'], row['payload_json'])
              ),
          };
          if (body.isEmpty || !matches('$searchTitle $chapter $body')) continue;
          if (offset > 0) {
            offset--;
            continue;
          }
          final snippet = extractSnippet(body, query);
          result.add(SearchHit(
            entityType: kind,
            entityKey: row['id'],
            bookKey: row['book_key'] ?? '',
            title: kind == 'ai_session' ? searchTitle : title,
            chapter: kind == 'ai_session' ? title : chapter,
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
          if (result.length == limit) return (result, offset);
        }
      } finally {
        stmt.dispose();
      }
    }
    return (result, offset);
  }

  // The settings page requests this list only on expansion. Search results
  // never transmit the rest of the library's filenames or titles.
  List<Map<String, Object?>> pendingBooks() => [
        for (final r in db.db.select('''
      SELECT b.book_key,b.title,b.file_sha256,c.state
      FROM (${_coverage(false)}) c JOIN books b ON b.book_key=c.book_key
      WHERE c.state IN ('missing','stale') ORDER BY c.state DESC,b.title,b.book_key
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
      if (_closed) return getStatus();
      return reindexLibrary(
          force: force, bookKey: bookKey, selection: selection);
    }
    _forcing = force;
    _selectedBuild = selection != null;
    _buildingBook = bookKey;
    _error = false;
    _keywordTask.start();
    final report = await (_library = _scan(force, bookKey, selection)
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

  Future<Map<String, dynamic>> _scan(
      bool force, String? bookKey, Map<String, String>? selection) async {
    final books = db.db.select('''
      SELECT b.book_key,b.file_sha256,e.reason FROM books b
      JOIN blobs bl ON bl.sha256=b.file_sha256
      LEFT JOIN fts_current s ON s.book_key=b.book_key
      LEFT JOIN fts_extraction_errors e ON e.book_key=s.book_key
      WHERE $_eligible ${bookKey == null ? '' : 'AND b.book_key=?'}
      AND (? OR s.book_key IS NULL OR (? AND e.reason IS NOT NULL))
    ''', [
      if (bookKey != null) bookKey,
      force ? 1 : 0,
      selection != null || bookKey != null ? 1 : 0
    ]);
    var processed = 0, readable = 0, passages = 0;
    for (final b in books) {
      if (_closed) break;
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
    if (bookKey == null && selection == null) {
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
        'format' => '无法解析原件，请检查文件是否完整、格式是否正确。',
        'pdf' => '无法提取 PDF 页文字，请检查原件、保护限制和服务器的 PDF 工具。',
        _ => '无法读取原件，请检查文件和权限后重试。'
      };

  Map<String, dynamic> pdfGaps(int offset) {
    const limit = 5;
    final rows = _coveragePages.books().skip(offset).take(limit + 1).toList();
    return {'books': rows.take(limit).toList(), 'hasMore': rows.length > limit};
  }

  // Only the dedicated settings request includes titles, edition hashes,
  // task failures and page ranges. Ordinary searches keep aggregate counts.
  Map<String, dynamic> catalog() {
    final model = semantics.selected;
    final vectors = model == null ? null : semantics.bookStates(model);
    final gaps = {
      for (final item in _coveragePages.books()) item['bookKey']: item
    };
    final editions = <String, String?>{};
    final books = <Map<String, dynamic>>[];
    for (final r in db.db.select('''
      SELECT b.book_key,b.title,b.author,lower(b.format) AS format,
        b.file_sha256,c.state,c.passage_count,c.limited,c.reason
      FROM books b LEFT JOIN (${_coverage(false)}) c ON c.book_key=b.book_key
      WHERE b.is_deleted=0 ORDER BY b.title,b.book_key
    ''')) {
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
      final semantic = switch (format) {
        _ when format != 'epub' && format != 'pdf' => 'unsupported',
        _ when keyword == 'unavailable' => 'unavailable',
        'pdf' when const {'empty', 'limited', 'failed'}.contains(keyword) =>
          keyword,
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
      s.passage_count,s.limited,s.indexed_at_ms,g.gap_pages,e.reason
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
      SELECT COUNT(*) AS total,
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
      'indexedBooks': row['ready'],
      'failedBooks': row['failed'],
      'extractionFailedBooks': row['extraction_errors'],
      'emptyBooks': row['empty'],
      'unavailableBooks': row['unavailable'],
      'staleBooks': row['stale'],
      'unindexedBooks': row['missing'],
      'pendingBooks': row['stale'] + row['missing'],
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
          if (state == 'stale') status['staleBooks']--;
        }
        status['pendingBooks'] =
            status['staleBooks'] + status['unindexedBooks'];
      }
    }
    final reasons = <String>[
      if (status['totalBooks'] == 0) '没有可检索的原件',
      if (status['unindexedBooks'] > 0) '${status['unindexedBooks']} 本尚未建立正文索引',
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

  /// Runs a full-library or per-book FTS5 search.
  /// When [maxProgressRatio] is provided (`0.0..1.0`), passage hits beyond the
  /// user's read-so-far section ratio are strictly filtered out (spoiler guard).
  List<SearchHit> search({
    required String query,
    String scope = 'all',
    String? bookKey,
    double? maxProgressRatio,
    bool relaxed = false,
    int limit = 40,
  }) =>
      _search(db.db,
          query: query,
          scope: scope,
          bookKey: bookKey,
          limit: limit,
          relaxed: relaxed,
          maxProgressRatio: maxProgressRatio);

  static Future<List<SearchHit>> searchPage(String path,
          {required String query,
          required String scope,
          String? bookKey,
          bool exact = false,
          required int offset,
          required int limit}) =>
      Isolate.run(() {
        final connection = sqlite3.open(path, mode: OpenMode.readOnly);
        try {
          // Keep the live overlay and the indexed results in the same snapshot
          // when a manual update is publishing rows in another isolate.
          connection.execute('BEGIN');
          return _search(connection,
              query: query,
              scope: scope,
              bookKey: bookKey,
              exact: exact,
              offset: offset,
              limit: limit + 1);
        } finally {
          connection.dispose();
        }
      });

  static String _preview(String raw, String query) {
    final snippet = extractSnippet(raw, query, radius: 700);
    return '${snippet.pre}${snippet.match}${snippet.post}';
  }

  static List<SearchHit> _search(
    Database connection, {
    required String query,
    required String scope,
    String? bookKey,
    double? maxProgressRatio,
    bool relaxed = false,
    bool exact = false,
    int limit = 40,
    int offset = 0,
  }) {
    // unicode61 indexes Latin words at token boundaries. An exact literal
    // may begin inside one (or consist entirely of punctuation). Only the
    // ideographs explicitly separated at indexing time are safe prefilters.
    final literal = exact && scope == 'passages';
    final candidates = literal
        ? RegExp(r'[\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF]+')
            .allMatches(query)
            .map((m) => m[0]!)
            .join(' ')
        : query;
    final ftsExpr = buildFtsMatchQuery(candidates, relaxed: relaxed);
    final useFts = ftsExpr.isNotEmpty;
    if (!useFts && !literal) return const [];

    final normalizedScope = scope.toLowerCase().trim();
    final (live, remainingOffset) = normalizedScope == 'passages' ||
            connection.select('SELECT 1 FROM fts_dirty LIMIT 1').isEmpty
        ? (const <SearchHit>[], offset)
        : _recent(connection, normalizedScope, bookKey, query, ftsExpr, offset,
            limit.clamp(1, 101));
    if (live.length >= limit) return live;
    offset = remainingOffset;
    limit -= live.length;
    final where = <String>[
      if (useFts) 'fts_passages MATCH ?',
      "(b.is_deleted=0 OR (entity_type='ai_session' AND p.book_key=''))",
      "CASE WHEN entity_type='passage' THEN EXISTS (SELECT 1 FROM fts_current s WHERE s.book_key=p.book_key AND p.rowid BETWEEN s.first_row AND s.last_row) ELSE NOT EXISTS (SELECT 1 FROM fts_dirty d WHERE d.kind=p.entity_type AND d.id=p.entity_key) END"
    ];
    final params = <Object?>[if (useFts) ftsExpr];

    if (normalizedScope == 'books') {
      where.add("entity_type = 'book'");
    } else if (normalizedScope == 'passages') {
      where.add("entity_type = 'passage'");
      if (exact) {
        // FTS can match a prefix or words in a different order. Check the
        // actual phrase before pagination, on the read-only search isolate.
        final spaces = RegExp(r'\s+');
        final needle = query.trim().replaceAll(spaces, ' ').toLowerCase();
        final compact = needle.contains(' ');
        if (!compact && needle.toUpperCase() == needle) {
          where.add('instr(p.body_raw, ?)>0');
          params.add(needle);
        } else {
          connection.createFunction(
            functionName: 'anx_contains_phrase',
            argumentCount: const AllowedArgumentCount(1),
            deterministic: true,
            function: (args) {
              final body = args.first as String;
              final text = compact ? body.replaceAll(spaces, ' ') : body;
              return text.toLowerCase().contains(needle) ? 1 : 0;
            },
          );
          where.add('anx_contains_phrase(p.body_raw)');
        }
      }
    } else if (normalizedScope == 'annotations') {
      // Filter before ranking. A discussion with many matching replies must
      // not displace a permitted annotation, or reveal a private match.
      where.add(
          "entity_type = 'note' AND EXISTS (SELECT 1 FROM notes n WHERE n.note_key=p.entity_key AND n.book_key=p.book_key AND n.is_deleted=0 AND n.type IN ('highlight','underline','bookmark'))");
    } else if (normalizedScope == 'reader_notes') {
      where.add(
          "entity_type = 'note' AND EXISTS (SELECT 1 FROM notes n WHERE n.note_key=p.entity_key AND n.book_key=p.book_key AND n.is_deleted=0 AND (n.type IN ('highlight','underline','bookmark') OR n.type GLOB 'thought:v1:user:*' OR n.type GLOB 'thought:v1:me:*'))");
    } else if (normalizedScope == 'notes') {
      where.add("entity_type = 'note'");
    } else if (normalizedScope == 'ai') {
      where.add("entity_type = 'ai_session'");
    }

    if (bookKey != null && bookKey.isNotEmpty) {
      where.add('p.book_key = ?');
      params.add(bookKey);
    }

    final safeLimit = limit.clamp(1, 101);
    // Fetch slightly more when spoiler filtering so we still return up to safeLimit.
    final fetchLimit = maxProgressRatio != null ? safeLimit * 3 : safeLimit;
    params.addAll([fetchLimit, offset]);

    final score =
        useFts ? 'bm25(fts_passages,0,0,0,0,0,0,0,0,0,2.0,1.0)' : '0.0';
    const fields = """
      entity_type, entity_key, p.book_key,
      CASE WHEN EXISTS (SELECT 1 FROM blobs bl WHERE bl.sha256=b.file_sha256)
           THEN b.file_sha256 END AS file_sha256,b.format,
      CASE WHEN entity_type='book' THEN b.cover_sha256 END AS cover_sha256,
      CASE WHEN entity_type='passage' AND lower(b.format)='pdf' THEN
        (SELECT x.revision FROM fts_sources x WHERE x.kind='passage' AND x.id=p.book_key)
      END AS pdf_revision,
      CASE WHEN entity_type='ai_session' THEN title_raw ELSE b.title END AS title_raw,
      CASE WHEN entity_type='ai_session' THEN COALESCE(b.title,'全局伴读') ELSE chapter_raw END AS chapter_raw,
      locator, body_raw, section_index, section_total
    """;
    // Ranking only needs FTS postings and document lengths. For common terms
    // avoid reading every matching body and joining it to the catalog. Keep
    // a small margin for stale rows, then retry with all filters before the
    // limit if the requested page might otherwise be incomplete.
    ResultSet? rows;
    if (normalizedScope == 'all' &&
        (bookKey == null || bookKey.isEmpty) &&
        maxProgressRatio == null &&
        offset < 1000) {
      final window = offset + fetchLimit + 32;
      final ranked = connection.select('''
        WITH top AS MATERIALIZED (
          SELECT rowid AS id, $score AS score FROM fts_passages
          WHERE fts_passages MATCH ? ORDER BY score, rowid LIMIT ?
        )
        SELECT $fields, top.score, (SELECT count(*) FROM top) AS candidates
        FROM top CROSS JOIN fts_passages p ON p.rowid=top.id
        LEFT JOIN books b ON p.book_key=b.book_key
        WHERE ${where.skip(1).join(' AND ')}
        ORDER BY top.score,top.id LIMIT ? OFFSET ?
      ''', [ftsExpr, window, fetchLimit, offset]);
      if (ranked.length == fetchLimit ||
          (ranked.isNotEmpty && ranked.first['candidates'] < window)) {
        rows = ranked;
      }
    }
    rows ??= connection.select('''
      SELECT $fields, $score AS score
      FROM fts_passages p
      LEFT JOIN books b ON p.book_key=b.book_key
      WHERE ${where.join(' AND ')}
      ORDER BY ${useFts ? 'score ASC,' : ''}p.rowid
      LIMIT ? OFFSET ?
    ''', params);

    final hits = <SearchHit>[];
    for (final r in rows) {
      final secIdx = (r['section_index'] as num?)?.toInt() ?? 0;
      final secTotal = math.max(1, (r['section_total'] as num?)?.toInt() ?? 1);
      final eType = r['entity_type'] as String;
      if (maxProgressRatio != null && eType == 'passage') {
        final maxSection = (maxProgressRatio.clamp(0.0, 1.0) * secTotal).ceil();
        if (secIdx > maxSection) continue;
      }

      final bodyRaw = r['body_raw'] as String? ?? '';
      final snippet = extractSnippet(bodyRaw, query);
      hits.add(
        SearchHit(
          entityType: eType,
          fileSha256: r['file_sha256'],
          pdfRevision: r['pdf_revision'],
          coverSha256: r['cover_sha256'],
          format: r['format'],
          preview: bodyRaw.length <= 1600 ? bodyRaw : _preview(bodyRaw, query),
          entityKey: r['entity_key'] as String,
          bookKey: r['book_key'] as String? ?? '',
          title: r['title_raw'] as String? ?? '',
          chapter: r['chapter_raw'] as String? ?? '',
          locator: r['locator'] as String? ?? '',
          snippetPre: snippet.pre,
          snippetMatch: snippet.match,
          snippetPost: snippet.post,
          sectionIndex: secIdx,
          sectionTotal: secTotal,
          rank: (r['score'] as num?)?.toDouble() ?? 0.0,
        ),
      );
      if (hits.length >= safeLimit) break;
    }
    return live.isEmpty ? hits : [...live, ...hits];
  }
}
