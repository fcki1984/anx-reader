import '../ai_failure.dart';

/// The only failure details shared with the chat and its history. Exceptions
/// from the search service can contain a private URL or a response body.
enum SearchIssue {
  permission('Search permission is off for this chat.'),
  model('The configured search model changed or is unavailable.'),
  book('A linked book or valid local book ID is required. Ask which book.'),
  source('The book edition or passage could not be verified.'),
  timeout('Search timed out before verification.'),
  failed('The search could not be completed.');

  const SearchIssue(this.description);
  final String description;

  static SearchIssue fromError(Object error) => switch (error) {
        SearchFailure failure => failure.issue,
        _ => AiFailure.classify(error) == AiFailure.timeout ? timeout : failed,
      };

  static SearchIssue fromCode(Object? code) =>
      values.where((value) => value.name == code).firstOrNull ?? failed;

  Map<String, dynamic> envelope(String tool) => {
        'status': 'error',
        'name': tool,
        'reason': name,
        'message': description,
      };
}

class SearchFailure extends StateError {
  SearchFailure(this.issue) : super(issue.description);
  final SearchIssue issue;
}

/// Per-call counters. Search terms and rejected snippets stay in the child.
class SearchReport {
  int rounds = 0;
  bool reusedClues = false;
  bool foundCandidates = false;
  final modes = <String>[];

  Map<String, dynamic> summary(int returned) => {
        'rounds': rounds,
        if (modes.isNotEmpty) 'modes': modes,
        if (reusedClues) 'reusedClues': true,
        if (returned == 0) ...{
          'outcome': foundCandidates ? 'filtered' : 'empty',
          'hint': foundCandidates
              ? 'Matches were found but none were selected as evidence. State this limitation.'
              : 'No matches were found. Do not infer the answer from absence.',
        },
      };
}
