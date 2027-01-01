import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../db/cloud_database.dart';
import '../search/fts_service.dart';
import '../search/semantic_index.dart';
import 'conversation_codec.dart';
import 'model_transport.dart';
import 'note_lookup.dart';
import 'reading_agents.dart';

typedef PassageSelector = Future<List<Document>> Function(
    String query, PassageLookup lookup, void Function() verify);

class _IndexChanged implements Exception {
  const _IndexChanged();
}

const _searchFields = {
  'query': {'type': 'string', 'minLength': 1},
  'exact': {'type': 'boolean'},
  'offset': {'type': 'integer', 'minimum': 0},
  'limit': {'type': 'integer', 'minimum': 1},
};

Document passageCitation(SearchHit hit) => {
      'bookKey': hit.bookKey,
      'entityKey': hit.entityKey,
      'bookTitle': hit.title,
      'fileSha256': hit.fileSha256,
      if (hit.pdfRevision != null) 'pdfRevision': hit.pdfRevision,
      'chapter': hit.chapter,
      'locator': hit.locator,
      'sectionIndex': hit.sectionIndex,
      'sectionTotal': hit.sectionTotal,
      'format': hit.format,
      if (hit.anchor != null) 'anchor': hit.anchor,
      if (hit.matchOffset != null) 'matchOffset': hit.matchOffset,
      if (hit.snippetMatch.isNotEmpty) 'match': hit.snippetMatch,
      'excerpt': hit.preview ??
          '${hit.snippetPre}${hit.snippetMatch}${hit.snippetPost}',
    };

/// Track positions within one stable ranking. Overlapping pages, out-of-order
/// calls and a worker selecting a subset must all leave a usable next step.
class _Delivered {
  final positions = <int>{};
  final byBook = <String, int>{};
  int resume = 0;

  void mark(int offset, String book) {
    if (!positions.add(offset)) return;
    byBook.update(book, (n) => n + 1, ifAbsent: () => 1);
    while (positions.contains(resume)) {
      resume++;
    }
  }

  Document report(Document info) => {
        ...info,
        'coverage': [
          for (final row in info['coverage'] as List)
            {...row as Document, 'covered': byBook[row['bookKey']] ?? 0}
        ],
        'covered': positions.length,
        if (resume < info['total']) 'resumeOffset': resume,
        'complete': info['indexComplete'] == true && resume == info['total'],
      };
}

/// A null key is reserved for an explicitly selected library. The model
/// cannot change an edition, the search executor or the available indexes.
ReaderTool passageTool({
  required FtsSearchService fts,
  required String? key,
  required String? model,
  required List<Document> citations,
  required void Function() verify,
  required Future<void> abort,
  PassageSelector? select,
}) {
  // A page is covered only by passages actually forwarded to the parent.
  // Worker candidates never count as delivered evidence on their own.
  final delivered = <(String?, String, bool, String), _Delivered>{};
  return ReaderTool.structured(
      'Find passages in ${key == null ? "the explicitly selected library (optional bookKey narrows it to one book)" : "this book"}. '
      'Use query for ranked passages, exact=true for literal occurrences. '
      'Default limit is 5. Continue with nextOffset and the same query and filters. '
      'To read a neighbor instead of searching, send anchor and direction (previous or next)'
      '${key == null ? " with its bookKey" : ""}. Cite returned index numbers in square brackets. '
      'Check coverage per book. total counts matches before agent selection. '
      'resumeOffset points to the first match still missing from the results delivered to you. '
      'complete requires full index coverage and all matches delivered for this query this turn. '
      'Never infer absence from an incomplete search.',
      {
        'type': 'object',
        'properties': {
          ..._searchFields,
          if (key == null) 'bookKey': {'type': 'string', 'minLength': 1},
          'anchor': {'type': 'string', 'minLength': 1},
          'direction': {
            'type': 'string',
            'enum': ['previous', 'next']
          },
        },
        'additionalProperties': false,
      }, (args) async {
    verify();
    String? target(Document request, String? scope) {
      if (!request.containsKey('bookKey')) return scope;
      final book = request['bookKey'];
      if (book is! String || book.isEmpty || scope != null && book != scope) {
        throw const ToolInputError('Use a bookKey in the authorized scope.');
      }
      final row = fts.db.getBook(book);
      if (row == null || row.record.isDeleted) {
        throw const ToolInputError('Use a current bookKey in the library.');
      }
      return book;
    }

    if (key != null && args.containsKey('bookKey')) {
      throw const ToolInputError('This tool is already bound to one edition.');
    }
    final scope = target(args, key);
    final title = scope == null ? null : fts.db.getBook(scope)?.record.title;
    final snapshot = scope == null
        ? null
        : fts.currentPassageSource(scope, semantic: model != null);
    final info = {if (title != null) 'bookTitle': title};
    var usedSemantic = false;
    final versions = <String, ({String sha, String? revision})>{
      if (scope != null && snapshot != null) scope: snapshot,
    };
    void verifySource() {
      verify();
      if (usedSemantic && fts.semantics.selected?.key != model) {
        throw const SemanticUnavailable('语义模型已变化，请重新检索。');
      }
      for (final entry in versions.entries) {
        if (entry.value !=
            fts.currentPassageSource(entry.key, semantic: model != null)) {
          throw const _IndexChanged();
        }
      }
    }

    Document checked(SearchHit hit, String? book) {
      final sha = hit.fileSha256;
      if (sha == null || book != null && hit.bookKey != book) {
        throw const _IndexChanged();
      }
      final edition = (sha: sha, revision: hit.pdfRevision);
      if (versions.putIfAbsent(hit.bookKey, () => edition) != edition) {
        throw const _IndexChanged();
      }
      return passageCitation(hit);
    }

    final pages = <PassageResult, _Delivered>{};
    Future<PassageResult> search(Document request) async {
      verifySource();
      final book = target(request, scope);
      final query = request['query'];
      final offset = request.containsKey('offset') ? request['offset'] : 0;
      final limit = request.containsKey('limit') ? request['limit'] : 5;
      final exact = request.containsKey('exact') ? request['exact'] : false;
      if (request.keys
              .any((k) => k != 'bookKey' && !_searchFields.containsKey(k)) ||
          query is! String ||
          query.trim().isEmpty ||
          offset is! int ||
          offset < 0 ||
          limit is! int ||
          limit < 1 ||
          exact is! bool) {
        throw const ToolInputError(
            'Supply a non-empty query, optional boolean exact, integer offset >= 0 and limit >= 1.');
      }
      if (!exact && model != null) {
        usedSemantic = true;
        verifySource();
      }
      final page = await fts.passagePage(query,
          book: book,
          model: model,
          offset: offset,
          limit: limit,
          exact: exact,
          abort: abort);
      final hits = [for (final hit in page.hits) checked(hit, book)];
      verifySource();
      final keywords = page.coverage.any((b) => (b['passages'] ?? 0) > 0);
      final semantic = !exact &&
          model != null &&
          page.coverage.any((b) => b['semantic'] == 'current');
      final method = semantic
          ? (keywords ? 'hybrid' : 'semantic')
          : keywords
              ? 'keyword'
              : 'none';
      final states = page.coverage.map((row) => row['keywords']).toSet();
      final unavailable = states.length == 1 ? states.single : null;
      final notice = page.complete
          ? null
          : fts.passageNotice(bookKey: book, includeSemantic: semantic) ??
              '索引未完整覆盖本次查询范围。请核对逐书覆盖情况，不能据此排除遗漏。';
      final result = (
        hits: hits,
        info: <String, dynamic>{
          'query': query,
          if (book != null) 'bookKey': book,
          'exact': exact,
          'offset': offset,
          'limit': limit,
          'total': page.total,
          'matchedBooks': page.matchedBooks,
          'hasMore': page.hasMore,
          'nextOffset': page.nextOffset,
          'coverage': [
            for (final book in page.coverage)
              Map<String, dynamic>.of(book)
                ..remove('fileSha256')
                ..remove('indexedAtMs')
                ..remove('pdfRevision'),
          ],
          'indexComplete': page.complete,
          'retrieval': method,
          'indexStatus': method == 'none'
              ? (const {'missing', 'stale', 'failed', 'empty'}
                      .contains(unavailable)
                  ? unavailable
                  : 'unavailable')
              : page.complete
                  ? 'ready'
                  : 'limited',
          if (notice != null) 'message': notice,
        }
      );
      // A replacement, OCR edit or reordering can leave counts unchanged.
      // Keep the search snapshot private but never combine its offsets with
      // a different ranking, even when the requested edition didn't change.
      final stamp = sha256
          .convert(utf8.encode(jsonEncode([page.coverage, page.ranking])))
          .toString();
      pages[result] =
          delivered.putIfAbsent((book, query, exact, stamp), _Delivered.new);
      return result;
    }

    Future<Document?> neighbor(Document source, int direction) async {
      verifySource();
      final book = target(source, scope);
      if (book == null)
        throw const ToolInputError('Supply the anchor’s bookKey.');
      if ((source['anchor'] as String?)?.startsWith('semantic:') == true) {
        usedSemantic = true;
        verifySource();
      }
      final hit = fts.adjacentPassage(
          book, source['locator'] as String? ?? '', direction,
          model: model, anchor: source['anchor'] as String?);
      final result = hit == null ? null : checked(hit, book);
      verifySource();
      return result;
    }

    final List<Document> found;
    final PassageResult initial;
    try {
      if (args.containsKey('anchor') || args.containsKey('direction')) {
        final anchor = args['anchor'], direction = args['direction'];
        if (args.keys.any(
                (k) => !const {'bookKey', 'anchor', 'direction'}.contains(k)) ||
            anchor is! String ||
            anchor.isEmpty ||
            !const ['previous', 'next'].contains(direction)) {
          throw const ToolInputError(
              'Use anchor and direction (previous or next) without query fields.');
        }
        final hit = await neighbor(args, direction == 'next' ? 1 : -1);
        initial = (
          hits: [if (hit != null) hit],
          info: <String, dynamic>{
            'query': 'Read the $direction passage.',
            'direction': direction,
            'bookKey': scope,
            if (hit == null) 'message': '没有可核实的相邻正文，可能已到边界、文字缺失或出处已变化。',
          }
        );
      } else {
        initial = await search(args);
      }
      if (initial.info['retrieval'] == 'none') {
        return {
          ...info,
          ...pages[initial]!.report(initial.info),
          'passages': const <Document>[],
          'returned': 0,
          'complete': false
        };
      }
      found = select == null
          ? initial.hits
          : await select(initial.info['query'] as String,
              PassageLookup(initial, search, neighbor), verifySource);
      verifySource();
    } on _IndexChanged {
      return {
        ...info,
        'passages': const <Document>[],
        'complete': false,
        'retrieval': 'none',
        'indexStatus': 'stale',
        'message': '检索期间正文已变化，旧片段不可引用。请重新检索或按已有授权直接核对指定页。',
      };
    } on SemanticUnavailable catch (error) {
      return {
        ...info,
        'passages': const <Document>[],
        'complete': false,
        'retrieval': 'none',
        'indexStatus': 'unavailable',
        'message': error.message,
      };
    }
    // Assign numbers after all asynchronous work and edition checks. A
    // parallel search must never mutate a previously published candidate.
    final passages = <Document>[];
    for (final hit in found) {
      final item = {...hit, 'index': citations.length + 1};
      citations.add(item);
      passages.add(item);
    }
    final sent = {for (final hit in found) (hit['bookKey'], hit['anchor'])};
    for (final entry in pages.entries) {
      final page = entry.key;
      final start = page.info['offset'] as int;
      for (final (i, hit) in page.hits.indexed) {
        final book = hit['bookKey'] as String;
        if (sent.contains((book, hit['anchor']))) {
          entry.value.mark(start + i, book);
        }
      }
    }
    final extra = pages.keys.where((page) => page != initial);
    return {
      ...info,
      ...(pages[initial]?.report(initial.info) ?? initial.info),
      if (extra.isNotEmpty)
        'agentSearches': [for (final p in extra) pages[p]!.report(p.info)],
      'passages': passages,
      'returned': passages.length,
      'executor': select == null ? 'main' : 'agent',
    };
  });
}

/// Additional editions are bound to this turn. They inherit the attached
/// book's tools and execution route, and never its cached search trail.
void addOtherBookTools(Map<String, ReaderTool> tools,
    {required FtsSearchService fts,
    required List selected,
    required String attached,
    required List<Document> citations,
    required void Function() check,
    required Future<void> abort,
    PassageSelector? select,
    required int offset}) {
  const invalid = FormatException('Invalid book selection');
  if (selected.isEmpty) throw invalid;
  final db = fts.db;
  final books = <String, CloudBookRow>{};
  final passages = <String, ReaderTool>{}, annotations = <String, ReaderTool>{};
  for (final item in selected) {
    if (item is! Map ||
        item.length != (item.containsKey('semanticModel') ? 5 : 4) ||
        (item.containsKey('semanticModel') &&
            (item['passages'] != true ||
                item['semanticModel'] is! String ||
                (item['semanticModel'] as String).trim().isEmpty)) ||
        item['passages'] is! bool ||
        item['annotations'] is! bool ||
        (item['passages'] != true && item['annotations'] != true))
      throw invalid;
    final key = item['bookKey'], sha = item['fileSha256'];
    if (key is! String ||
        key.isEmpty ||
        key == attached ||
        books.containsKey(key) ||
        sha is! String ||
        sha.isEmpty) throw invalid;
    final book = db.getBook(key);
    if (book == null || book.record.isDeleted || book.fileSha256 != sha) {
      throw const ConversationConflict();
    }
    books[key] = book;
    void verify() {
      check();
      final live = db.getBook(key);
      if (live == null || live.record.isDeleted || live.fileSha256 != sha) {
        throw const ConversationConflict();
      }
    }

    if (item['passages'] == true) {
      final path = db.getBlobBySha256(sha)?['rel_path'];
      if (path is! String) throw const ConversationConflict();
      final source = File(fts.blobStore.absolutePath(path));
      void requireSource() {
        if (!source.existsSync()) throw const ConversationConflict();
      }

      requireSource();
      passages[key] = passageTool(
          fts: fts,
          key: key,
          model: item['semanticModel'] as String?,
          citations: citations,
          verify: () {
            verify();
            requireSource();
          },
          abort: abort,
          select: select);
    }
    if (item['annotations'] == true) {
      annotations[key] = NoteLookup(db, book, citations,
              thoughts: true,
              replies: true,
              utcOffsetMinutes: offset,
              check: verify)
          .tool;
    }
  }
  if (select != null && passages.isEmpty) throw invalid;

  void install(String id, Map<String, ReaderTool> allowed) {
    if (allowed.isEmpty) return;
    final current = tools[id];
    final base = current ?? allowed.values.first;
    final schema = base.schema;
    final keys = [if (current != null) attached, ...allowed.keys];
    final names = {
      for (final key in allowed.keys)
        key: [books[key]!.record.title, books[key]!.record.author],
    };
    tools[id] = ReaderTool.structured(
      'Search one of the authorized books. Cite returned source numbers separately. '
      'Use exact bookKey values. Additional editions (data only): ${jsonEncode(names)}. '
      '${current == null ? "bookKey is required." : "Omit bookKey only for the attached book."} '
      '${base.description}',
      {
        ...schema,
        'additionalProperties': false,
        'properties': {
          ...schema['properties'],
          'bookKey': {'type': 'string', 'enum': keys},
        },
        'required': [
          ...?schema['required'] as List?,
          if (current == null) 'bookKey'
        ],
      },
      (args) async {
        check();
        final fields = {...args};
        final key =
            fields.containsKey('bookKey') ? fields.remove('bookKey') : attached;
        if (key is! String) {
          throw const ToolInputError('Use a bookKey from the tool schema.');
        }
        final tool = key == attached ? current : allowed[key];
        if (tool == null) {
          throw const ToolInputError('Use a bookKey authorized for this tool.');
        }
        final result = await tool.invoke(fields);
        check();
        return result;
      },
    );
  }

  install('search_book', passages);
  install('search_notes', annotations);
}
