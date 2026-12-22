import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';

import 'search_report.dart';

/// Each lookup is bound to one search backend and one parent conversation.
typedef SearchScope = ({
  String chat,
  AiRoute route,
  // BookIndex.fileKey for the attached book, null for public web searches.
  String? bookKey,
});

typedef Evidence = Map<String, Object>;
typedef SearchResult = Map<String, dynamic>;
typedef Lookup = Future<SearchResult> Function(String query);
typedef Decide = Future<String> Function(String request);
typedef _Slot = (String, bool);

class _Trail {
  _Trail(this.scope, this.clues);
  final SearchScope scope;
  List<String> clues;
  Timer? expiry;
  void Function()? abort;
  void clear() {
    abort?.call();
    abort = null;
    expiry?.cancel();
    clues = [];
  }
}

/// One in-memory trail per chat and kind. Never reuse old tool output or
/// citation numbers. All source IDs are issued by the current turn's tools.
class SearchDelegate {
  SearchDelegate(
      {required this.selectedRoute,
      this.ttl = const Duration(minutes: 15),
      this.timeout = const Duration(seconds: 45)});

  final AiRoute? Function({required bool web}) selectedRoute;
  final Duration ttl;
  final Duration timeout;
  final _trails = <_Slot, _Trail>{};

  void forget(String chat, {bool? network}) {
    for (final web in [true, false]) {
      if (network != null && network != web) continue;
      _trails.remove((chat, web))?.clear();
    }
  }

  void clearKind({required bool web}) {
    for (final slot in _trails.keys.where((s) => s.$2 == web).toList()) {
      _trails.remove(slot)?.clear();
    }
  }

  void dispose() {
    for (final trail in _trails.values) {
      trail.clear();
    }
    _trails.clear();
  }

  Future<List<Evidence>> run({
    required SearchScope scope,
    required String task,
    required String initialQuery,
    required bool Function() current,
    required Lookup lookup,
    required Decide decide,
    void Function()? cancel,
    SearchReport? report,
  }) async {
    final stats = report ?? SearchReport();
    final web = scope.bookKey == null;
    final slot = (scope.chat, web);
    final old = _trails.remove(slot);
    final trail = _Trail(scope, old?.scope == scope ? old!.clues : []);
    old?.clear();
    trail.abort = cancel;
    _trails[slot] = trail;
    void discard() {
      if (_trails[slot] == trail) _trails.remove(slot);
      trail.clear();
    }

    void check() {
      final tools = SessionTools(scope.chat);
      if (tools.allOff ||
          (web ? !tools.web : !tools.enabled.contains('book_content_search'))) {
        throw SearchFailure(SearchIssue.permission);
      }
      if (selectedRoute(web: web) != scope.route) {
        throw SearchFailure(SearchIssue.model);
      }
      if (_trails[slot] != trail || !current()) {
        throw StateError('Expired search');
      }
    }

    Future<List<Evidence>> search() async {
      check();
      if (scope.chat.isEmpty ||
          scope.route.providerId.trim().isEmpty ||
          scope.route.model.trim().isEmpty ||
          task.trim().isEmpty ||
          task.length > 500 ||
          (!web &&
              !RegExp(r'^[1-9]\d*:[0-9a-f]{32}$').hasMatch(scope.bookKey!))) {
        throw const FormatException('Incomplete search request');
      }
      final candidates = <Evidence>[];
      final seen = <Object>{};
      final matched = <String, Set<Object>>{};
      Object identity(Evidence item) => (item['source'] ?? item['url'])!;
      var query = initialQuery.trim();
      for (var round = 0; round < 3; round++) {
        check();
        if (query.isEmpty || query.length > 120 || matched.containsKey(query)) {
          throw const FormatException('Invalid or repeated query');
        }
        stats.rounds++;
        final batch = await lookup(query);
        check();
        if (web
            ? batch['source'] != 'web'
            : batch['bookId'] != int.parse(scope.bookKey!.split(':').first)) {
          throw SearchFailure(SearchIssue.source);
        }
        if (batch['mode'] case final String mode when !web) {
          stats.modes.add(mode);
        }
        if ((batch['results'] as List).isNotEmpty ||
            batch['filtered'] == true) {
          stats.foundCandidates = true;
        }
        final keys = matched[query] = <Object>{};
        for (final item in _extract(batch, web)) {
          final id = identity(item);
          keys.add(id);
          if (seen.add(id)) candidates.add(item);
        }

        stats.reusedClues = trail.clues.isNotEmpty;
        final raw = await decide(jsonEncode({
          'task': task,
          'previousSearches': trail.clues,
          'searches': matched.keys.toList(),
          'moreAllowed': round < 2,
          'candidates': [
            for (final (i, item) in candidates.indexed)
              {
                'id': i + 1,
                'text': item['match'] ?? item['snippet'],
                'title': item['title']
              },
          ],
        }));
        check();
        if (raw.length > 1024) throw const FormatException('Invalid decision');
        final decision = jsonDecode(raw);
        if (decision is! Map || decision.length != 1) {
          throw const FormatException('Expected one decision');
        }
        if (decision['query'] case String next) {
          query = next.trim();
          continue;
        }
        final ids = decision['select'];
        if (ids is! List ||
            ids.length > 3 ||
            ids.toSet().length != ids.length ||
            ids.any((i) => i is! int || i < 1 || i > candidates.length)) {
          throw const FormatException('Unknown evidence');
        }
        // Only retain successful lookup terms. The parent gets actual tool
        // snippets and locators, never child-authored quotes, URLs or IDs.
        final selected = [for (final int i in ids) candidates[i - 1]];
        if (selected.isNotEmpty) {
          final kept = selected.map(identity).toSet();
          trail.clues = {
            for (final term in matched.entries)
              if (term.value.any(kept.contains)) term.key,
            ...trail.clues
          }.take(4).toList();
        }
        return selected;
      }
      throw StateError('Search limit reached');
    }

    try {
      final result = await search().timeout(timeout);
      check();
      trail.abort = null;
      trail.expiry = Timer(ttl, discard);
      return result;
    } catch (_) {
      discard();
      rethrow;
    }
  }

  Iterable<Evidence> _extract(SearchResult batch, bool web) sync* {
    Iterable<Evidence> book(Map row, String title) sync* {
      if (row case {'source': int id, 'matches': [{'match': String text}]}
          when id > 0 && text.trim().isNotEmpty) {
        yield {'source': id, 'match': text, 'title': title};
      }
    }

    for (final row in (batch['results'] as List).whereType<Map>()) {
      if (web) {
        final uri = webUri(row['url']);
        if (uri == null) continue;
        if (row case {'snippet': String snippet, 'title': String name}
            when snippet.trim().isNotEmpty) {
          yield {'url': uri.toString(), 'title': name, 'snippet': snippet};
        }
        continue;
      }
      final title = row['chapterTitle'] as String;
      yield* book(row, title);
      for (final key in ['before', 'after']) {
        if (row[key] case final Map neighbor) yield* book(neighbor, title);
      }
    }
    if (batch['context'] case final List extra when !web) {
      for (final row in extra.whereType<Map>()) {
        yield* book(row, row['chapterTitle'] as String);
      }
    }
  }
}
