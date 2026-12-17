import 'dart:async';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';

import 'base_tool.dart';
import 'input/book_content_search_input.dart';
import 'repository/book_content_search_repository.dart';

class BookContentSearchTool
    extends RepositoryTool<BookContentSearchInput, Map<String, dynamic>> {
  BookContentSearchTool(this._repository, {this.onlyBookId})
      : super(
          name: 'book_content_search',
          description:
              'Search this book locally. For follow-ups, restate the subject and action from the conversation. Start with auto using the whole question. Verify similar names, titles, pronouns and negation against the text. If a translated name is missing, try the original spelling if known. Use keyword with the name alone and includeContext. Cite the returned source numbers for both identity and event. State what is unknown.',
          inputJsonSchema: const {
            'type': 'object',
            'properties': {
              'bookId': {
                'type': 'integer',
                'description':
                    'Local book ID. Omit for the attached book. Clarify an unknown book instead of guessing its ID.',
              },
              'keyword': {
                'type': 'string',
                'description':
                    'Required. A short question or phrase for auto or semantic, the exact text for keyword.',
              },
              'mode': {
                'type': 'string',
                'enum': ['auto', 'keyword', 'semantic'],
                'description':
                    'Auto combines local keyword and semantic evidence when indexed. Keyword and semantic request only that method.',
              },
              'includeContext': {
                'type': 'boolean',
                'description':
                    'Optional. Add up to two adjacent excerpts from the same chapter or PDF page, each with its own source when available. Adjacency alone does not establish identity.',
              },
              'maxResults': {
                'type': 'integer',
                'description':
                    'Optional. Caps how many chapter-level matches are returned (range 1-10, default set by backend).',
              },
              'maxSnippets': {
                'type': 'integer',
                'description':
                    'Optional. Max number of snippet excerpts per chapter (range 1-10). Lower this when you only need a quick preview.',
              },
              'maxCharacters': {
                'type': 'integer',
                'description':
                    'Optional. Truncates each snippet to the specified character budget (100-2000) for concise responses.',
              },
            },
            'required': ['keyword'],
          },
          timeout: const Duration(seconds: 20),
        );

  final BookContentSearchRepository _repository;
  final int? onlyBookId;

  @override
  BookContentSearchInput parseInput(Map<String, dynamic> json) {
    final id = json['bookId'] ??
        json['book_id'] ??
        onlyBookId ??
        _repository.sources?.bookId;
    if (id is! int ||
        id <= 0 ||
        (json.containsKey('bookId') && json['bookId'] != id) ||
        (json.containsKey('book_id') && json['book_id'] != id)) {
      throw const FormatException(
          'Missing or conflicting book ID. Clarify the book.');
    }
    return BookContentSearchInput.fromJson(
        {'mode': 'auto', ...json, 'bookId': id});
  }

  @override
  Future<Map<String, dynamic>> run(BookContentSearchInput input) async {
    if (onlyBookId != null && input.bookId != onlyBookId) {
      throw ArgumentError('The discussion is limited to the attached book.');
    }
    return _repository.search(input);
  }
}

final AiToolDefinition bookContentSearchToolDefinition = AiToolDefinition(
  id: 'book_content_search',
  displayNameBuilder: (L10n l10n) => l10n.aiToolBookContentSearchName,
  descriptionBuilder: (L10n l10n) => l10n.aiToolBookContentSearchDescription,
  build: (context) => BookContentSearchTool(context.bookContentSearchRepository,
          onlyBookId: context.discussion ? context.sources!.bookId : null)
      .tool,
);
