import 'package:langchain_core/tools.dart';

import 'ai_tool_registry.dart';
import 'base_tool.dart';
import 'tool_search.dart';

/// Only these read-only operations may be added by a model-generated query.
/// New tools, edits and network access require selection by the reader's turn.
const _discoverable = {
  'calculator',
  'current_time',
  'mindmap_draw',
  'study_cards',
  'book_content_search',
  'bookshelf_lookup',
  'notes_search',
  'current_notes_digest',
  'reading_history',
  'current_reading_metadata',
  'current_book_toc',
  'current_chapter_content',
  'chapter_content_by_href',
  'tags_list',
  'books_tags_list',
};

Map<String, String> _descriptions(Iterable<Tool> tools) => {
      for (final tool in tools)
        tool.name: AiToolRegistry.byId(tool.name)?.descriptionOrDefault() ??
            tool.description,
    };

/// An attached passage is evidence, never a request to change settings or
/// use the network. The composer prefixes each quoted line with '>'.
String toolIntent(String input) {
  final lines = input.split('\n');
  if (lines.length > 1 &&
      lines.first.startsWith('[') &&
      lines.first.endsWith(']')) {
    lines.removeAt(0);
  }
  return lines
      .where((line) => !line.trimLeft().startsWith('>'))
      .join('\n')
      .trim();
}

/// Returns a request-local, growable list. The runner reads it again after
/// discovery, so the model only sees schemas for the tools it needs.
Future<List<Tool>> selectTurnTools(List<Tool> granted, String query,
    {bool bookAttached = false}) async {
  final available = {for (final tool in granted) tool.name: tool};
  final hasBook = bookAttached ||
      available.containsKey('load_reading_skill') ||
      available.containsKey('current_book_toc');
  final active = <Tool>[
    if (available.remove('load_reading_skill') case final skill?) skill,
    if (hasBook)
      if (available.remove('book_content_search') case final search?) search,
  ];
  final intent = toolIntent(query);
  final matches =
      await ToolSearch.select(intent, _descriptions(available.values));
  // Query ranking decides membership, not schema order. Reordering the
  // same tools invalidates the response cache before the first message.
  for (final id in matches.toList()..sort()) {
    // Ambiguous two-character matches shouldn't inject entire schemas
    // mid-conversation. Discovery can still request these read-only tools.
    if (hasBook && RegExp(r'[\u3400-\u9fff]').hasMatch(intent)) {
      final hint = switch (id) {
        'chapter_content_by_href' => r'章|[节節]|第.{1,6}回|chapter|href',
        'reading_history' =>
          r'阅读|閱讀|看[书書]|[时時][长長]|多久|[統统][計计]|[历歷]史|reading|minutes?|hours?',
        'current_reading_metadata' =>
          r'作者|[书書]名|[进進]度|[读讀]到哪|出版|元[数數][据據]|author|title|progress',
        _ => null,
      };
      if (hint != null &&
          !RegExp(hint, caseSensitive: false).hasMatch(intent)) {
        continue;
      }
    }
    active.add(available.remove(id)!);
  }
  available.removeWhere((id, _) => !_discoverable.contains(id));
  if (available.isNotEmpty) {
    active.add(_DiscoverTools(active, available).tool);
  }
  return active;
}

class _DiscoverTools extends RepositoryTool<JsonMap, JsonMap> {
  _DiscoverTools(this.active, this.available)
      : super(
          name: 'discover_tools',
          description:
              'Find a missing read-only tool by task, e.g. book lookup, highlights, '
              'reading history, chapters, or study aids. New tools become available '
              'on the next step. This does not execute them or change permissions.',
          inputJsonSchema: const {
            'type': 'object',
            'properties': {
              'query': {
                'type': 'string',
                'description': 'Short task description'
              },
            },
            'required': ['query'],
            'additionalProperties': false,
          },
        );

  final List<Tool> active;
  final Map<String, Tool> available;

  @override
  JsonMap parseInput(JsonMap json) => json;

  @override
  Future<JsonMap> run(JsonMap input) async {
    final query = input['query'];
    if (input.length != 1 || query is! String || query.trim().isEmpty) {
      throw const FormatException('Expected one task description.');
    }
    final matches = await ToolSearch.select(
        query, _descriptions(available.values),
        limit: 3);
    final added = <String>[];
    for (final id in matches) {
      final tool = available.remove(id);
      if (tool == null) continue;
      active.add(tool);
      added.add(id);
    }
    return {'added': added};
  }
}
