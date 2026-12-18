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
              'Search the book locally. For a named character, first use mode=keyword with ONLY the exact name and includeContext=true. For other questions use auto with subject and action, resolving pronouns from history. If inconclusive, retry with a shorter phrase or the original spelling if known. Never merge similar names without evidence. Cite [n] for both identity and event using source numbers. State gaps.',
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
                    'One exact literal for keyword (e.g. 张三, never 张三 车站). A short question for auto or semantic.',
              },
              'mode': {
                'type': 'string',
                'enum': ['auto', 'keyword', 'semantic'],
                'description':
                    'keyword for exact names or quotes. auto combines lexical and semantic search when indexed. semantic for meaning alone.',
              },
              'includeContext': {
                'type': 'boolean',
                'description':
                    'Optional. Add up to two adjacent excerpts from the same chapter or PDF page, each with its own source when available. Adjacency alone does not establish identity.',
              },
              'maxResults': {
                'type': 'integer',
                'description': 'Limit results to 1-10 passages or chapters.',
              },
              'maxSnippets': {
                'type': 'integer',
                'description':
                    'Reader fallback only: snippets per chapter (1-10).',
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
