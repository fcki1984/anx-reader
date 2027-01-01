import 'dart:convert';
import 'dart:io';

import '../db/cloud_database.dart';
import '../search/fts_service.dart';
import '../search/semantic_index.dart';
import 'conversation_codec.dart';
import 'model_transport.dart';
import 'note_lookup.dart';

typedef PassageSelector = Future<List<Document>> Function(
    String query,
    Future<List<Document>> Function(String term) lookup,
    void Function() verify);

class _IndexChanged implements Exception {
  const _IndexChanged();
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
  return ReaderTool(
      'Find passages in ${key == null ? "the explicitly selected library" : "this book"}. '
          'Use the supplied citation numbers in square brackets. If coverage is incomplete, '
          'do not mistake unavailable text for a negative result.',
      'query', (query) async {
    verify();
    final status = fts.getStatus(bookKey: key);
    final words = status['indexedBooks'] > 0;
    final title = key == null ? null : fts.db.getBook(key)?.record.title;
    final snapshot = key == null
        ? null
        : fts.currentPassageSource(key, semantic: model != null);
    final info = {if (title != null) 'bookTitle': title};
    if ((!words && model == null) || (key != null && snapshot == null)) {
      return {
        ...info,
        'passages': const <Document>[],
        'retrieval': 'none',
        'indexStatus': status['staleBooks'] > 0
            ? 'stale'
            : status['unindexedBooks'] > 0
                ? 'missing'
                : status['emptyBooks'] > 0
                    ? 'empty'
                    : status['extractionFailedBooks'] > 0
                        ? 'failed'
                        : 'unavailable',
        'message': fts.passageNotice(bookKey: key),
      };
    }

    // Recheck every edition sent to a worker, even if it is later omitted
    // from the final citations. An OCR correction invalidates a PDF layer
    // independently of the book's SHA and the conversation's revision.
    final versions = <String, ({String sha, String? revision})>{
      if (key != null && snapshot != null) key: snapshot,
    };
    void verifySource() {
      verify();
      for (final entry in versions.entries) {
        if (entry.value !=
            fts.currentPassageSource(entry.key, semantic: model != null)) {
          throw const _IndexChanged();
        }
      }
    }

    Future<List<Document>> lookup(String term) async {
      verifySource();
      final hits = key == null
          ? await fts.searchLibrary(term, model: model, abort: abort)
          : await fts.searchBook(key, term, model: model, abort: abort);
      for (final hit in hits) {
        final sha = hit.fileSha256;
        if (sha == null || (key != null && hit.bookKey != key))
          throw const _IndexChanged();
        final edition = (sha: sha, revision: hit.pdfRevision);
        if (versions.putIfAbsent(hit.bookKey, () => edition) != edition) {
          throw const _IndexChanged();
        }
      }
      verifySource();
      return [
        for (final hit in hits)
          {
            'bookKey': hit.bookKey,
            'bookTitle': hit.title,
            'chapter': hit.chapter,
            'locator': hit.locator,
            'excerpt':
                '${hit.snippetPre}${hit.snippetMatch}${hit.snippetPost}'.trim(),
          }
      ];
    }

    final List<Document> found;
    try {
      found = select == null
          ? await lookup(query)
          : await select(query, lookup, verifySource);
      verifySource();
    } on _IndexChanged {
      return {
        ...info,
        'passages': const <Document>[],
        'retrieval': 'none',
        'indexStatus': 'stale',
        'message': '检索期间正文已变化，旧片段不可引用。请重新检索或按已有授权直接核对指定页。',
      };
    } on SemanticUnavailable {
      return {
        ...info,
        'passages': const <Document>[],
        'retrieval': 'none',
        'indexStatus': 'unavailable',
        'message': '检索期间语义索引已变化，暂时无法提供可靠结果。请重新检索。',
      };
    }
    final notice =
        fts.passageNotice(bookKey: key, includeSemantic: model != null);
    // Assign numbers after all asynchronous work and edition checks. A
    // parallel search must never mutate a previously published candidate.
    final passages = <Document>[];
    for (final hit in found) {
      final item = {...hit, 'index': citations.length + 1};
      citations.add(item);
      passages.add(item);
    }
    return {
      ...info,
      'passages': passages,
      'executor': select == null ? 'main' : 'agent',
      'retrieval': model == null
          ? 'keyword'
          : words
              ? 'hybrid'
              : 'semantic',
      'indexStatus': notice == null ? 'ready' : 'limited',
      if (notice != null) 'message': notice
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
