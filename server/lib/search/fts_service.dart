import 'dart:convert';
import 'dart:math' as math;

import '../db/cloud_database.dart';
import '../storage/blob_store.dart';
import '../storage/book_text_extractor.dart';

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
      };
}

/// Full-library SQLite FTS5 indexing & CJK-aware search service covering
/// books metadata, EPUB/PDF/TXT text passages, notes/thoughts, and AI chats.
class FtsSearchService {
  FtsSearchService({
    required this.db,
    required this.blobStore,
  });

  final CloudDatabase db;
  final BlobStore blobStore;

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
      } else if (RegExp(r'[\s\p{P}\p{S}]', unicode: true).hasMatch(ch)) {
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

    final tokenRe = RegExp(
      r'[\u2E80-\u2EFF\u2F00-\u2FDF\u3040-\u30FF\u31F0-\u31FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF]+|[A-Za-z0-9_]+',
    );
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
      'the', 'and', 'for', 'that', 'this', 'with', 'from', 'what', 'why',
      'how', 'who', 'where', 'when', 'does', 'mean', 'about', 'into', 'are',
    };
    const cjkStop = {
      '什么', '怎么', '为什么', '如何', '意思', '意味', '请问', '一下',
      '这个', '那个', '这里', '那里', '关于', '以及', '可以', '是否',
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
    final qClean = rawQuery.trim().toLowerCase();
    var idx = qClean.isEmpty ? -1 : lower.indexOf(qClean);
    var matchLen = qClean.length;

    if (idx < 0 && qClean.isNotEmpty) {
      final subTokens = qClean
          .split(RegExp(r'\s+'))
          .where((s) => s.isNotEmpty)
          .toList();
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
    final post =
        compact.substring(idx + matchLen, end) + (end < compact.length ? '…' : '');
    return (pre: pre, match: hit, post: post);
  }

  /// Syncs lightweight metadata rows (books, notes, AI sessions) into FTS5.
  Future<void> syncMetadataIndex() async {
    await db.writeTxn(() {
      db.db.execute(
        "DELETE FROM fts_passages WHERE entity_type IN ('book', 'note', 'ai_session')",
      );

      final books = db.db.select(
        'SELECT book_key, title, author, description FROM books WHERE is_deleted = 0',
      );
      final titleByBook = <String, String>{};
      final stmt = db.db.prepare('''
        INSERT INTO fts_passages (
          entity_type, entity_key, book_key, title_raw, chapter_raw,
          locator, body_raw, section_index, section_total,
          search_title, search_body
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''');
      try {
        for (final b in books) {
          final key = b['book_key'] as String;
          final title = b['title'] as String? ?? '';
          final author = b['author'] as String? ?? '';
          final desc = b['description'] as String? ?? '';
          titleByBook[key] = title;
          final bodyRaw = [
            if (author.isNotEmpty) '作者：$author',
            if (desc.isNotEmpty) desc,
          ].join(' · ');
          stmt.execute([
            'book',
            key,
            key,
            title,
            author,
            '',
            bodyRaw.isEmpty ? title : bodyRaw,
            0,
            1,
            tokenizeForFts('$title $author'),
            tokenizeForFts('$title $author $desc'),
          ]);
        }

        final notes = db.db.select(
          '''
          SELECT note_key, book_key, cfi, chapter, content, reader_note
          FROM notes WHERE is_deleted = 0
          ''',
        );
        for (final n in notes) {
          final nKey = n['note_key'] as String;
          final bKey = n['book_key'] as String;
          final cfi = n['cfi'] as String? ?? '';
          final chapter = n['chapter'] as String? ?? '';
          final content = n['content'] as String? ?? '';
          final thought = n['reader_note'] as String? ?? '';
          final combined = [
            if (content.isNotEmpty) content,
            if (thought.isNotEmpty) thought,
          ].join('\n');
          if (combined.trim().isEmpty) continue;
          final bookTitle = titleByBook[bKey] ?? bKey;
          stmt.execute([
            'note',
            nKey,
            bKey,
            bookTitle,
            chapter,
            cfi,
            combined,
            0,
            1,
            tokenizeForFts('$bookTitle $chapter'),
            tokenizeForFts(combined),
          ]);
        }

        final sessions = db.db.select(
          'SELECT session_id, book_key, title, payload_json FROM ai_sessions WHERE is_deleted = 0',
        );
        for (final s in sessions) {
          final sid = s['session_id'] as String;
          final bKey = s['book_key'] as String? ?? '';
          final title = s['title'] as String? ?? 'AI 对话';
          var textBuf = StringBuffer(title);
          try {
            final payload =
                jsonDecode(s['payload_json'] as String) as Map<String, dynamic>;
            final messages = payload['messages'] as List? ?? const [];
            for (final m in messages) {
              if (m is Map) {
                final c = m['content']?.toString() ?? '';
                if (c.isNotEmpty) {
                  textBuf.write('\n');
                  textBuf.write(c);
                }
              }
            }
          } catch (_) {}
          final bodyRaw = textBuf.toString();
          stmt.execute([
            'ai_session',
            sid,
            bKey,
            title,
            bKey.isNotEmpty ? (titleByBook[bKey] ?? '') : '全局伴读',
            sid,
            bodyRaw,
            0,
            1,
            tokenizeForFts(title),
            tokenizeForFts(bodyRaw),
          ]);
        }
      } finally {
        stmt.dispose();
      }
    });
  }

  /// Extracts & indexes full text for one book if missing or SHA-256 changed.
  Future<int> indexBookIfNeeded(String bookKey, {bool force = false}) async {
    final rows = db.db.select(
      '''
      SELECT b.book_key, b.title, b.format, b.file_sha256, bl.rel_path
      FROM books b
      LEFT JOIN blobs bl ON bl.sha256 = b.file_sha256
      WHERE b.book_key = ? AND b.is_deleted = 0
      ''',
      [bookKey],
    );
    if (rows.isEmpty) return 0;
    final row = rows.first;
    final sha = row['file_sha256'] as String?;
    final relPath = row['rel_path'] as String?;
    final format = (row['format'] as String? ?? 'epub').toLowerCase();
    final title = row['title'] as String? ?? bookKey;

    if (sha == null || sha.isEmpty || relPath == null || relPath.isEmpty) {
      return 0;
    }

    if (!force) {
      final status = db.db.select(
        'SELECT file_sha256, passage_count FROM fts_book_status WHERE book_key = ?',
        [bookKey],
      );
      if (status.isNotEmpty && status.first['file_sha256'] == sha) {
        return status.first['passage_count'] as int? ?? 0;
      }
    }

    final passages = await BookTextExtractor.extractFile(
      filePath: blobStore.absolutePath(relPath),
      format: format,
    );

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await db.writeTxn(() {
      db.db.execute(
        "DELETE FROM fts_passages WHERE entity_type = 'passage' AND book_key = ?",
        [bookKey],
      );
      final stmt = db.db.prepare('''
        INSERT INTO fts_passages (
          entity_type, entity_key, book_key, title_raw, chapter_raw,
          locator, body_raw, section_index, section_total,
          search_title, search_body
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''');
      try {
        for (var i = 0; i < passages.length; i++) {
          final p = passages[i];
          stmt.execute([
            'passage',
            '$bookKey#$i',
            bookKey,
            title,
            p.chapter,
            p.locator,
            p.body,
            p.sectionIndex,
            p.sectionTotal,
            tokenizeForFts('$title ${p.chapter}'),
            tokenizeForFts(p.body),
          ]);
        }
      } finally {
        stmt.dispose();
      }
      db.db.execute(
        '''
        INSERT OR REPLACE INTO fts_book_status
          (book_key, file_sha256, passage_count, indexed_at_ms)
        VALUES (?, ?, ?, ?)
        ''',
        [bookKey, sha, passages.length, nowMs],
      );
    });
    return passages.length;
  }

  /// Indexes all unindexed (or forced all) books plus fresh metadata rows.
  Future<Map<String, dynamic>> reindexLibrary({bool force = false}) async {
    final books = db.db.select(
      '''
      SELECT book_key FROM books
      WHERE is_deleted = 0 AND file_sha256 IS NOT NULL AND file_sha256 != ''
      ''',
    );
    var booksProcessed = 0;
    var passagesIndexed = 0;
    for (final b in books) {
      final key = b['book_key'] as String;
      final count = await indexBookIfNeeded(key, force: force);
      booksProcessed++;
      passagesIndexed += count;
    }
    // Remove passages of deleted books
    await db.writeTxn(() {
      db.db.execute('''
        DELETE FROM fts_passages
        WHERE entity_type = 'passage'
          AND book_key NOT IN (SELECT book_key FROM books WHERE is_deleted = 0)
      ''');
      db.db.execute('''
        DELETE FROM fts_book_status
        WHERE book_key NOT IN (SELECT book_key FROM books WHERE is_deleted = 0)
      ''');
    });
    await syncMetadataIndex();
    return {
      'booksProcessed': booksProcessed,
      'passagesIndexed': passagesIndexed,
      ...getStatus(),
    };
  }

  Map<String, dynamic> getStatus() {
    final totalBooks = db.db.select(
          'SELECT COUNT(*) AS c FROM books WHERE is_deleted = 0',
        ).first['c'] as int? ??
        0;
    final indexedBooks = db.db.select(
          'SELECT COUNT(*) AS c FROM fts_book_status',
        ).first['c'] as int? ??
        0;
    final totalPassages = db.db.select(
          "SELECT COUNT(*) AS c FROM fts_passages WHERE entity_type = 'passage'",
        ).first['c'] as int? ??
        0;
    final lastIndexedAtMs = db.db.select(
          'SELECT MAX(indexed_at_ms) AS m FROM fts_book_status',
        ).first['m'] as int? ??
        0;
    return {
      'totalBooks': totalBooks,
      'indexedBooks': indexedBooks,
      'totalPassages': totalPassages,
      'lastIndexedAtMs': lastIndexedAtMs,
    };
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
  }) {
    final ftsExpr = buildFtsMatchQuery(query, relaxed: relaxed);
    if (ftsExpr.isEmpty) return const [];

    final where = <String>['fts_passages MATCH ?'];
    final params = <Object?>[ftsExpr];

    final normalizedScope = scope.toLowerCase().trim();
    if (normalizedScope == 'books') {
      where.add("entity_type = 'book'");
    } else if (normalizedScope == 'passages') {
      where.add("entity_type = 'passage'");
    } else if (normalizedScope == 'notes') {
      where.add("entity_type = 'note'");
    } else if (normalizedScope == 'ai') {
      where.add("entity_type = 'ai_session'");
    }

    if (bookKey != null && bookKey.isNotEmpty) {
      where.add('book_key = ?');
      params.add(bookKey);
    }

    final safeLimit = limit.clamp(1, 100);
    // Fetch slightly more when spoiler filtering so we still return up to safeLimit.
    final fetchLimit = maxProgressRatio != null ? safeLimit * 3 : safeLimit;
    params.add(fetchLimit);

    final rows = db.db.select(
      '''
      SELECT entity_type, entity_key, book_key, title_raw, chapter_raw,
             locator, body_raw, section_index, section_total,
             bm25(fts_passages, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2.0, 1.0) AS score
      FROM fts_passages
      WHERE ${where.join(' AND ')}
      ORDER BY score ASC
      LIMIT ?
      ''',
      params,
    );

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
    return hits;
  }
}
