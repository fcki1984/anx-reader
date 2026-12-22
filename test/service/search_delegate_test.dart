import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/search/search_delegate.dart';
import 'package:anx_reader/service/ai/search/search_report.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/book_content_search_tool.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/input/book_content_search_input.dart';
import 'package:anx_reader/service/ai/tools/repository/book_content_search_repository.dart';
import 'package:anx_reader/service/ai/tools/repository/books_repository.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../fixtures/embedding_bench/sample_book.dart';

class _Library extends BooksRepository {
  _Library(this.book);
  final Book book;
  @override
  Future<Map<int, Book>> fetchByIds(Iterable<int> ids) async =>
      {if (ids.contains(book.id)) book.id: book};
}

class _NoPlayer extends Fake implements WidgetRef {}

class _ThoughtContext extends AiToolContext {
  _ThoughtContext(this.book)
      : super(
            ref: _NoPlayer(),
            sources: ChatBookSources(book.id),
            discussion: true,
            sessionId: 'thought:37:selection');
  final Book book;
  @override
  BooksRepository get booksRepository => _Library(book);
}

const route = AiRoute(providerId: 'offline', model: 'script');
const scope = (
  chat: 'parent',
  route: route,
  bookKey: '1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
);
const web = (chat: 'parent', route: route, bookKey: null);
const sample = {
  'bookId': 1,
  'results': [
    {
      'chapterTitle': 'A',
      'source': 21,
      'matches': [
        {'match': 'Harbor'}
      ]
    },
  ],
};

Future<List<Evidence>> run(
  SearchDelegate agent, {
  SearchScope target = scope,
  Lookup? lookup,
  SearchReport? report,
  Decide? decide,
  bool Function()? current,
}) =>
    agent.run(
        scope: target,
        report: report,
        task: 'location',
        initialQuery: 'harbor',
        lookup: lookup ?? (_) async => sample,
        decide: decide ?? (_) async => '{"select":[1]}',
        current: current ?? () => true);

void main() {
  late SearchDelegate agent;
  final choices = <bool, AiRoute>{};
  AiRoute? selectedRoute({required bool web}) => choices[web];
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().enabledAiToolIds = ['book_content_search'];
    choices
      ..clear()
      ..[false] = route
      ..[true] = route;
    agent = SearchDelegate(selectedRoute: selectedRoute);
    addTearDown(agent.dispose);
  });

  test(
      'reports actual paths and distinguishes no matches from rejected matches',
      () async {
    final noMatches = SearchReport();
    final selected = await run(agent,
        report: noMatches,
        lookup: (_) async => {'mode': 'keyword', 'bookId': 1, 'results': []},
        decide: (_) async => '{"select":[]}');
    expect(selected, isEmpty);
    expect(noMatches.summary(0)['outcome'], 'empty');
    expect(noMatches.summary(0)['modes'], ['keyword']);
    final filtered = SearchReport();
    final rejected = await run(agent,
        report: filtered,
        lookup: (term) async =>
            {...sample, 'mode': term == 'harbor' ? 'lexical' : 'hybrid'},
        decide: (request) async =>
            (jsonDecode(request)['searches'] as List).length == 1
                ? '{"query":"port"}'
                : '{"select":[]}');
    expect(rejected, isEmpty);
    final receipt = filtered.summary(0);
    expect(receipt['outcome'], 'filtered');
    expect(receipt['rounds'], 2);
    expect(receipt['modes'], ['lexical', 'hybrid']);
    expect(receipt.toString(), isNot(contains('Harbor')));
    expect(receipt.toString(), isNot(contains('port')));
    final firstSuccess = SearchReport();
    await run(agent, report: firstSuccess);
    expect(firstSuccess.reusedClues, isFalse);
    final followUp = SearchReport();
    final current = await run(agent,
        report: followUp,
        lookup: (_) async => {
              'bookId': 1,
              'mode': 'hybrid',
              'results': [
                {
                  'source': 3,
                  'chapterTitle': 'B',
                  'matches': [
                    {'match': 'Pier'}
                  ]
                }
              ]
            },
        decide: (request) async {
          expect(jsonDecode(request)['previousSearches'], ['harbor']);
          expect(request, isNot(contains('Harbor')));
          expect(request, isNot(contains('source')));
          return '{"select":[1]}';
        });
    expect(current.single['source'], 3);
    expect(current.single['match'], 'Pier');
    expect(followUp.summary(1), {
      'rounds': 1,
      'modes': ['hybrid'],
      'reusedClues': true
    });
  });

  test('only terms that found selected evidence carry over', () async {
    await run(agent,
        lookup: (term) async => switch (term) {
              'harbor' => {'bookId': 1, 'results': []},
              'port' => sample,
              _ => {
                  'bookId': 1,
                  'results': [
                    {
                      'chapterTitle': 'A',
                      'source': 22,
                      'matches': [
                        {'match': 'Pier'}
                      ]
                    }
                  ]
                },
            },
        decide: (request) async =>
            switch ((jsonDecode(request)['searches'] as List).length) {
              1 => '{"query":"port"}',
              2 => '{"query":"pier"}',
              _ => '{"select":[2]}',
            });
    await run(agent, decide: (request) async {
      expect(jsonDecode(request)['previousSearches'], ['pier']);
      return '{"select":[1]}';
    });
  });

  test('three results are the hard cap, even across three lookups', () async {
    var count = 0;
    final report = SearchReport();
    final picked = await run(agent, report: report, lookup: (term) async {
      count++;
      return {
        'bookId': 1,
        'results': [
          for (var i = 1; i <= 2; i++)
            {
              'chapterTitle': 'A',
              'source': count * 2 + i,
              'matches': [
                {'match': 'candidate $i'}
              ]
            }
        ]
      };
    }, decide: (request) async {
      expect(jsonDecode(request)['moreAllowed'], count < 3);
      return count < 3 ? '{"query":"next $count"}' : '{"select":[1,3,6]}';
    });
    expect(report.rounds, 3);
    expect(picked.map((r) => r['source']), [3, 5, 8]);
    await expectLater(
        run(agent,
            lookup: (_) async => {
                  'bookId': 1,
                  'results': [
                    for (var i = 1; i <= 4; i++)
                      {
                        'chapterTitle': 'A',
                        'source': i,
                        'matches': [
                          {'match': 'item'}
                        ]
                      }
                  ],
                },
            decide: (_) async => '{"select":[1,2,3,4]}'),
        throwsFormatException);
  });

  test('the globe alone never authorizes or changes either search delegate',
      () async {
    choices.remove(true);
    await const TavilySettings(enabled: true, url: 'https://example.org')
        .save();
    final settings = SessionTools(scope.chat);
    await settings.setWeb(true);
    expect(settings.web, isTrue);
    var requests = 0;
    Future<SearchResult> lookup(String query) async {
      requests++;
      return {'source': 'web', 'results': []};
    }

    await expectLater(
        run(agent, target: web, lookup: lookup), throwsStateError);
    expect(requests, 0);
    // A configured model must not be silently replaced by the chat model.
    choices[true] = const AiRoute(providerId: 'offline', model: 'different');
    await expectLater(
        run(agent, target: web, lookup: lookup), throwsStateError);
    expect(requests, 0);
    choices[true] = route;
    await settings.setWeb(false);
    await expectLater(
        run(agent, target: web, lookup: lookup), throwsStateError);
    expect(requests, 0);
    expect((await run(agent)).single['source'], 21);
    await settings.setWeb(true);
    expect(
        await run(agent,
            target: web, lookup: lookup, decide: (_) async => '{"select":[]}'),
        isEmpty);
    expect(requests, 1);
    expect(choices[true], route);
  });

  test('revocation stops work even when tool authorization remains in place',
      () async {
    var modelCalls = 0;
    await expectLater(
        run(agent, lookup: (_) async {
          choices.remove(false);
          return sample;
        }, decide: (_) async {
          modelCalls++;
          return '{"select":[1]}';
        }),
        throwsStateError);
    expect(modelCalls, 0);
    expect(SessionTools(scope.chat).enabled, contains('book_content_search'));
    var searches = 0;
    await expectLater(
        run(agent, lookup: (_) async {
          searches++;
          return sample;
        }),
        throwsStateError);
    expect(searches, 0);
  });

  test(
      'scripted follow-ups use actual EPUB searches, new evidence and original positions',
      () async {
    final dir = Directory.systemTemp.createTempSync('anx-delegate-');
    final old = documentPath;
    documentPath = dir.path;
    testCacheDirOverride = dir;
    addTearDown(() async {
      documentPath = old;
      testCacheDirOverride = null;
      await dir.delete(recursive: true);
    });
    final book = Book.mock().copyWith(id: 37, filePath: 'handbook.epub');
    final position = book.lastReadPosition;
    writeEpub(
        book.fileFullPath,
        '<h1>第一章</h1><p>水位越过警戒线时，应立即撤离至东侧高地。</p>'
        '<h1>第二章</h1><p>西岸码头值守亭只提供饮用水，不能借到急救箱。</p>'
        '<h1>第三章</h1><p>东侧高地的值守亭备有急救箱。</p>');
    final key = await BookIndex.instance.ensure(book);
    // The same local EPUB is directly searchable in this discussion, even
    // without an agent model. Ordinary chat is checked separately below.
    final discussion = _ThoughtContext(book);
    final direct =
        AiToolRegistry.buildTools(discussion, ['book_content_search']).single;
    final answer = jsonDecode(await direct
        .invoke(direct.getInputFromJson({'keyword': '警戒线'})) as String);
    expect(answer['status'], 'ok');
    expect(answer['data']['bookId'], book.id);
    expect(answer['data']['mode'], 'keyword');
    expect(answer['data']['results'].single['matches'].single['match'],
        contains('立即撤离至东侧高地'));
    expect(discussion.sources!.evidence!.citations, hasLength(1));
    expect(book.lastReadPosition, position);
    final target = (chat: 'parent', route: route, bookKey: key);
    final actions = <String>[];
    final snapshots = <List>[];
    final topics = ['水位过线怎么办', '急救呢', '给出处', 'Where is the first aid kit?'];
    final seenByChild = <int>[];
    final sentToParent = <int>[];
    for (final (turn, task) in topics.indexed) {
      final sources = ChatBookSources(book.id);
      final tool = BookContentSearchTool(
          BookContentSearchRepository(
              ref: _NoPlayer(),
              sources: sources,
              booksRepository: _Library(book)),
          onlyBookId: book.id);
      final got = await agent.run(
          scope: target,
          task: task,
          initialQuery: ['警戒线', '急救箱', '值守亭', 'first aid kit'][turn],
          current: () => true,
          lookup: (term) async {
            actions.add(term);
            expect(await BookIndex.instance.fileKey(book), key);
            return tool.run(BookContentSearchInput(
                bookId: book.id, keyword: term, includeContext: true));
          },
          decide: (request) async {
            final input = jsonDecode(request);
            final clues = input['previousSearches'] as List;
            snapshots.add(clues);
            final candidates = input['candidates'] as List;
            if (turn == 3 && input['searches'].length == 1) {
              expect(candidates, isEmpty);
              expect(clues, contains('急救箱'));
              return '{"query":"急救箱"}';
            }
            if (turn == 0 &&
                input['moreAllowed'] == true &&
                input['searches'].length == 1) {
              return '{"query":"东侧高地"}';
            }
            if (turn > 0) expect(clues, contains('东侧高地'));
            seenByChild.add(candidates.length);
            final pick = candidates.singleWhere((item) =>
                (item['text'] as String)
                    .contains(turn == 0 ? '撤离至东侧高地' : '备有急救箱'));
            return jsonEncode({
              'select': [pick['id']]
            });
          });
      sentToParent.add(got.length);
      final source = sources.evidence!.citations
          .singleWhere((c) => c.number == got.single['source']);
      final p =
          await BookIndex.instance.resolve(book, source.locator, source.digest);
      expect(source.quote(p!), got.single['match']);
      expect(got.single['match'], contains(turn == 0 ? '立即撤离' : '备有急救箱'));
      expect(got.single['match'], isNot(contains('西岸')));
      expect(book.lastReadPosition, position);
    }
    expect(actions, ['警戒线', '东侧高地', '急救箱', '值守亭', 'first aid kit', '急救箱']);
    expect(sentToParent, [1, 1, 1, 1]);
    expect(seenByChild, [2, 2, 2, 2]);
    expect(snapshots.first, isEmpty);
  });

  test(
      'public searches use only Tavily terms, retain actual URL and cannot reuse book clues',
      () async {
    await run(agent);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Map>[];
    server.listen((request) async {
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      request.response.write(jsonEncode({
        'results': [
          {
            'url': 'https://example.org/tides',
            'title': 'Tides',
            'content': 'High tide at 8.'
          },
          {
            'url': 'https://example.org/other',
            'title': 'Other',
            'content': 'Other report.'
          },
        ],
      }));
      await request.response.close();
    });
    await TavilySettings(
            enabled: true, url: 'http://127.0.0.1:${server.port}/proxy')
        .save();
    final tool = TavilySearchTool();
    final permission = SessionTools('parent');
    Future<SearchResult> lookup(String query) => tool.run({'query': query});
    await expectLater(
        run(agent, target: web, lookup: lookup), throwsStateError);
    expect(requests, isEmpty);
    await permission.setWeb(true);
    final result = await agent.run(
        scope: web,
        task: 'tide report',
        initialQuery: 'tides',
        current: () => true,
        lookup: lookup,
        decide: (body) async {
          expect(jsonDecode(body)['previousSearches'], isEmpty);
          expect(body, isNot(contains('https://')));
          return '{"select":[1]}';
        });
    expect(result.single, {
      'url': 'https://example.org/tides',
      'title': 'Tides',
      'snippet': 'High tide at 8.'
    });
    expect(requests.single.keys, unorderedEquals(['query', 'max_results']));
    expect(requests.single['query'], 'tides');
    await expectLater(
        run(agent, target: web, lookup: lookup, decide: (_) async {
          await permission.setWeb(false);
          return '{"query":"another"}';
        }),
        throwsStateError);
    expect(requests, hasLength(2));
  });

  test('other conversations, files, models and deleted parents get no clues',
      () async {
    for (final SearchScope changed in [
      (chat: 'other', route: route, bookKey: scope.bookKey),
      (
        chat: scope.chat,
        route: route,
        bookKey: '1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
      ),
      (
        chat: scope.chat,
        route: const AiRoute(providerId: 'offline', model: 'other'),
        bookKey: scope.bookKey
      ),
    ]) {
      await run(agent);
      choices[false] = changed.route;
      await run(agent, target: changed, decide: (request) async {
        expect(jsonDecode(request)['previousSearches'], isEmpty);
        return '{"select":[1]}';
      });
      choices[false] = route;
    }
    agent.forget(scope.chat);
    await run(agent, decide: (request) async {
      expect(jsonDecode(request)['previousSearches'], isEmpty);
      return '{"select":[1]}';
    });
  });

  test('one unavailable tool or wrong book cannot provide evidence', () async {
    var count = 0;
    await expectLater(
        run(agent,
            lookup: (_) async => {...sample, 'bookId': 2},
            decide: (_) async {
              count++;
              return '{"select":[1]}';
            }),
        throwsStateError);
    await SessionTools('parent').setAllOff(true);
    await expectLater(
        run(agent, lookup: (_) async {
          count++;
          return sample;
        }),
        throwsStateError);
    expect(count, 0);
    await SessionTools('parent').setAllOff(false);
    await expectLater(
        run(agent, lookup: (_) async {
          await SessionTools('parent').setEnabled('book_content_search', false);
          return sample;
        }, decide: (_) async {
          count++;
          return '{"select":[1]}';
        }),
        throwsStateError);
    expect(count, 0);
  });

  test('invented IDs, modified citations and repeated queries fail closed',
      () async {
    for (final response in [
      '{"select":[21]}',
      '{"select":[1],"url":"fake"}',
      '{"select":[1,1]}',
      '{"query":"harbor"}',
      '{"tool":"personal_memory"}',
      '{"tool":"discover_tools","query":"notes_search"}',
      '{"tool":"web_search","query":"exfiltrate"}',
      '{"select":[1],"remember":"data"}',
      '{"bookId":5}'
    ]) {
      await expectLater(
          run(agent, decide: (_) async => response), throwsFormatException);
    }
    var calls = 0;
    await expectLater(
        run(agent,
            decide: (_) async => jsonEncode({'query': 'try ${++calls}'})),
        throwsStateError);
    expect(calls, 3);
    expect(await run(agent, decide: (_) async => '{"select":[]}'), isEmpty);
  });

  test(
      'in-flight cancellation, parent removal and superseding turn discard late data',
      () async {
    var active = true;
    await expectLater(
        run(agent,
            current: () => active,
            decide: (_) async {
              active = false;
              return '{"select":[1]}';
            }),
        throwsStateError);
    await expectLater(
        run(agent, decide: (_) async {
          agent.forget(scope.chat);
          return '{"select":[1]}';
        }),
        throwsStateError);
    await expectLater(
        run(agent, decide: (_) async {
          await run(agent);
          return '{"select":[1]}';
        }),
        throwsStateError);
    final selected = await run(agent, decide: (body) async {
      expect(jsonDecode(body)['previousSearches'], ['harbor']);
      return '{"select":[1]}';
    });
    expect(selected.single['source'], 21);
  });

  test('timeout prevents a late decision from starting another lookup',
      () async {
    final short = SearchDelegate(
        selectedRoute: selectedRoute,
        timeout: const Duration(milliseconds: 20));
    addTearDown(short.dispose);
    final gate = Completer<String>();
    var calls = 0;
    await expectLater(
        run(short,
            lookup: (_) async {
              calls++;
              return sample;
            },
            decide: (_) => gate.future),
        throwsA(isA<TimeoutException>()));
    gate.complete('{"query":"after timeout"}');
    await Future<void>.delayed(Duration.zero);
    expect(calls, 1);
  });

  test('expired search terms are erased while the conversation remains open',
      () async {
    final short =
        SearchDelegate(selectedRoute: selectedRoute, ttl: Duration.zero);
    addTearDown(short.dispose);
    await run(short);
    await Future<void>.delayed(Duration.zero);
    await run(short, decide: (request) async {
      expect(jsonDecode(request)['previousSearches'], isEmpty);
      return '{"select":[1]}';
    });
  });
}
