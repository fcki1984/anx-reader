import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/chapter_content_bridge.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:langchain_core/tools.dart';

import 'ai_tool_registry.dart';
import 'base_tool.dart';
import 'books_tags_list_tool.dart';
import 'repository/chapter_content_repository.dart';
import 'tags_list_tool.dart';

/// Two public queries, each backed by two independent, pre-existing grants.
/// Omission and an explicit parameter are different capabilities. Invalid
/// inputs must never fall back to the other capability.
enum ScopedQuery {
  chapter('read_chapter', 'current_chapter_content', 'chapter_content_by_href',
      'href'),
  tags('query_tags', 'tags_list', 'books_tags_list', 'bookIds');

  const ScopedQuery(this.id, this.implicit, this.explicit, this.parameter);
  final String id, implicit, explicit, parameter;
  bool owns(String scope) => scope == implicit || scope == explicit;

  static String nameForScope(String scope) =>
      values.where((q) => q.owns(scope)).firstOrNull?.id ?? scope;

  static Iterable<String> scopes(Tool tool) sync* {
    final query = values.where((q) => q.id == tool.name).firstOrNull;
    if (query == null) {
      yield tool.name;
      return;
    }
    final schema = tool.inputJsonSchema;
    if ((schema['required'] as List?)?.contains(query.parameter) != true) {
      yield query.implicit;
    }
    if ((schema['properties'] as Map).containsKey(query.parameter)) {
      yield query.explicit;
    }
  }

  JsonMap schema(Set<String> grants) => {
        'type': 'object',
        'additionalProperties': false,
        if (!grants.contains(implicit)) 'required': [parameter],
        'properties': {
          if (this == chapter) ...{
            if (grants.contains(explicit))
              'href': {
                'type': 'string',
                'minLength': 1,
                'description': 'Exact href from this book’s current TOC.'
              },
            'maxCharacters': {
              'type': 'integer',
              'minimum': 500,
              'maximum': 12000,
            },
          } else if (grants.contains(explicit))
            'bookIds': {
              'type': 'array',
              'minItems': 1,
              'items': {'type': 'integer', 'minimum': 1},
            },
        },
      };
}

class ScopedQueryTool extends RepositoryTool<JsonMap, Object> {
  ScopedQueryTool(this.query, this.context, Set<String> grants)
      : _grants = grants.where(query.owns).toSet(),
        super(
          name: query.id,
          description: [
            if (query == ScopedQuery.chapter) ...[
              'Read up to 12000 characters without moving the reader.',
              if (grants.contains(query.implicit))
                'Omit href to read the active chapter or nearby PDF pages.',
              if (grants.contains(query.explicit))
                'Supply href to read a specific chapter. Never substitute a different chapter.',
            ] else ...[
              if (grants.contains(query.implicit))
                'Omit bookIds to list the tag dictionary only.',
              if (grants.contains(query.explicit))
                'List assigned tags only for explicitly provided bookIds.',
            ],
          ].join(' '),
          inputJsonSchema: query.schema(grants),
          timeout: const Duration(seconds: 8),
        );

  final AiToolContext context;
  final ScopedQuery query;
  final Set<String> _grants;

  @override
  JsonMap parseInput(JsonMap json) => json;

  @override
  Future<Object> run(JsonMap input) async {
    final specified = input.containsKey(query.parameter);
    final scope = specified ? query.explicit : query.implicit;
    if (!_grants.contains(scope)) throw StateError('Scope not granted: $scope');
    context.checkPermission(scope);
    if (query == ScopedQuery.tags) {
      final result = specified
          ? await BooksTagsListTool(context.tagRepository).run(input)
          : await TagsListTool(context.tagRepository).run(input);
      context.checkPermission(scope);
      return result;
    }

    final max =
        input.containsKey('maxCharacters') ? input['maxCharacters'] : 12000;
    final href = input['href'];
    if (input.keys.any((key) => key != 'href' && key != 'maxCharacters') ||
        max is! int ||
        max <= 0 ||
        specified && (href is! String || href.trim().isEmpty)) {
      throw const FormatException(
          'Expected an exact href and/or a positive character limit.');
    }
    final ref = context.ref;
    context.checkBook();
    final reading = ref.read(currentReadingProvider);
    final bridge = ref.read(chapterContentBridgeProvider);
    final target = specified ? href as String : reading.chapterHref;
    final toc = ref.read(bookTocProvider);
    TocItem? find(List<TocItem> items) {
      for (final item in items) {
        if (item.href == target) return item;
        final child = find(item.subitems);
        if (child != null) return child;
      }
      return null;
    }

    final entry = specified ? find(toc) : null;
    if (specified && (entry == null || target != target?.trim())) {
      throw StateError('Missing chapter in the current TOC. Refresh the TOC.');
    }
    if (!specified && !context.hasCurrentChapter) {
      throw StateError('No active chapter or PDF page.');
    }
    const repository = ChapterContentRepository();
    final content = specified
        ? await repository.fetchByHref(ref, href: target!, maxCharacters: max)
        : await repository.fetchCurrent(ref, maxCharacters: max);
    context.checkPermission(scope);
    context.checkBook();
    final latest = ref.read(currentReadingProvider);
    if (!identical(ref.read(chapterContentBridgeProvider), bridge) ||
        !identical(ref.read(bookTocProvider), toc) ||
        (!specified &&
            (latest.chapterHref != target ||
                reading.book!.isPdf &&
                    latest.chapterCurrentPage != reading.chapterCurrentPage))) {
      throw StateError(
          'Chapter changed while reading. Request the chapter again.');
    }
    if (content.isEmpty) throw StateError('No readable text in this chapter.');
    return {
      'bookId': reading.book!.id,
      'title': entry?.label ?? reading.chapterTitle,
      'href': target,
      if (!specified && reading.book!.isPdf) 'page': reading.chapterCurrentPage,
      'content': content,
    };
  }
}
