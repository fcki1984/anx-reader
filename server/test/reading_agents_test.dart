import 'dart:convert';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/chat_compaction.dart';
import 'package:anx_cloud_server/services/reading_agents.dart';
import 'package:anx_sync_core/memory_candidates.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  test(
      '200 turns, 8 per batch, split twice and keep complete originals and current question',
      () async {
    final raw = {
      'id': 'long',
      'messages': [
        for (int i = 1; i <= 200; i++) ...[
          {'role': 'user', 'id': 'q$i', 'content': 'question-$i'},
          {'role': 'assistant', 'id': 'a$i', 'content': 'answer-$i'},
        ]
      ]
    };
    final before = jsonEncode(raw);
    final sizes = <int>[], ids = <String>[];
    final compressed = await compactBranch(raw, 399, (data) async {
      final b = jsonDecode(data);
      final turns = b['turns'] as List;
      sizes.add(turns.length);
      if (turns.length > 2 && ids.isEmpty) throw const ModelInputTooLarge();
      expect(b['prior'], ids.isEmpty ? '' : 'summary-${ids.length}');
      ids.addAll(turns.map((t) => t[0]['content'] as String));
      return 'summary-${ids.length}';
    });
    expect(sizes.take(4), [8, 4, 2, 2]);
    expect(sizes.every((x) => x <= 8), true);
    expect(ids, [for (int i = 1; i < 200; i++) 'question-$i']);
    expect(compressed, {'throughId': 'a199', 'summary': 'summary-199'});
    expect(before, jsonEncode(raw));
    var retries = 0;
    await expectLater(
        compactBranch(raw, 399, (s) async {
          retries++;
          return '';
        }),
        throwsFormatException);
    expect(retries, 3);
    expect(before, jsonEncode(raw));
  });
  test(
      'the other branch, tool arguments, attachment bytes and unrelated summary never enter the prompt',
      () {
    final raw = {
      'contextSummary': {'text': 'secret recap', 'throughId': 'a2'},
      'messages': [
        {
          'role': 'user',
          'id': 'q1',
          'content': 'question',
          'images': [
            {'data': 'private'}
          ]
        },
        {
          'role': 'assistant',
          'id': 'x',
          'internal': true,
          'content': 'secret tool'
        },
        {'role': 'assistant', 'id': 'a1', 'content': 'left'},
        {'role': 'assistant', 'id': 'a2', 'content': 'right', 'parent': 0},
        {'role': 'user', 'id': 'q2', 'content': 'more', 'parent': 2}
      ]
    };
    expect(ConversationCodec.prompt(raw).map((m) => m['content']),
        ['question\n[Image omitted]', 'left', 'more']);
    expect(
        ConversationCodec.prompt(raw, tip: 3, compressed: false)
            .last['content'],
        'right');
  });
  test(
      'context keeps system prompt and current turn, drops whole old turns, rejects oversize before sending',
      () async {
    final removed = <int>[];
    int calls = 0;
    final client = MockClient((request) async {
      calls++;
      expect(jsonDecode(request.body)['messages'], [
        {'role': 'system', 'content': 'system'},
        {'role': 'user', 'content': 'now'}
      ]);
      return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {'content': 'ok'}
              }
            ]
          }),
          200);
    });
    Future<void> run(String last) => streamModel(client,
        provider: {
          'model': 'test',
          'baseUrl': 'http://localhost',
          'contextLimit': 1024
        },
        systemPrompt: 'system',
        messages: [
          {'role': 'user', 'content': 'a' * 3500},
          {'role': 'assistant', 'content': 'old'},
          {'role': 'user', 'content': last}
        ],
        onDelta: (_) {},
        onTrim: removed.add);
    await run('now');
    expect(removed, [2]);
    await expectLater(run('x' * 4000), throwsA(isA<ModelInputTooLarge>()));
    expect(calls, 1);
  });
  test(
      'usage snapshots count once across four protocols, missing cache stays unknown',
      () {
    final u = ModelUsage();
    u.observe({
      'usage': {'prompt_tokens': 19}
    });
    u.observe({
      'usage': {
        'prompt_tokens': 20,
        'completion_tokens': 2,
        'prompt_tokens_details': {'cached_tokens': 16}
      }
    });
    u.finish();
    u.observe({
      'response': {
        'usage': {
          'input_tokens': 20,
          'output_tokens': 2,
          'input_tokens_details': {'cached_tokens': 16}
        }
      }
    });
    u.finish();
    u.observe({
      'message': {
        'usage': {
          'input_tokens': 2,
          'cache_creation_input_tokens': 2,
          'cache_read_input_tokens': 16
        }
      }
    });
    u.observe({
      'usage': {'output_tokens': 2}
    });
    u.finish();
    u.observe({
      'usageMetadata': {
        'promptTokenCount': 20,
        'candidatesTokenCount': 2,
        'cachedContentTokenCount': 16
      }
    });
    u.finish();
    expect(u.totals, {
      'inputTokens': 80,
      'outputTokens': 8,
      'cacheReadTokens': 64,
      'requestCount': 4,
      'firstInputTokens': 20,
      'firstCacheReadTokens': 16,
      'lastInputTokens': 20,
      'lastOutputTokens': 2,
      'requests': [
        {
          'request': 1,
          'inputTokens': 20,
          'cacheReadTokens': 16,
          'outputTokens': 2
        },
        {
          'request': 2,
          'inputTokens': 20,
          'cacheReadTokens': 16,
          'outputTokens': 2
        },
        {
          'request': 3,
          'inputTokens': 20,
          'cacheReadTokens': 16,
          'outputTokens': 2
        },
        {
          'request': 4,
          'inputTokens': 20,
          'cacheReadTokens': 16,
          'outputTokens': 2
        },
      ],
    });
    u.observe({
      'usage': {'prompt_tokens': 10}
    });
    u.finish();
    expect(u.totals, {
      'inputTokens': 90,
      'requestCount': 5,
      'firstInputTokens': 20,
      'firstCacheReadTokens': 16,
      'lastInputTokens': 10,
      'requests': [
        {
          'request': 1,
          'inputTokens': 20,
          'cacheReadTokens': 16,
          'outputTokens': 2
        },
        {
          'request': 2,
          'inputTokens': 20,
          'cacheReadTokens': 16,
          'outputTokens': 2
        },
        {
          'request': 3,
          'inputTokens': 20,
          'cacheReadTokens': 16,
          'outputTokens': 2
        },
        {
          'request': 4,
          'inputTokens': 20,
          'cacheReadTokens': 16,
          'outputTokens': 2
        },
        {'request': 5, 'inputTokens': 10},
      ],
    });
  });
  test(
      'memory selection accepts only original sentence numbers and excludes quotes, opt-out and code',
      () {
    expect(MemoryCandidates.sentences('> quoted\n我的长期目标是精读。\n“作者的话”\n怎么做？'),
        ['我的长期目标是精读。']);
    expect(MemoryCandidates.sentences('请不要记住，我喜欢游泳。'), isEmpty);
    expect(MemoryCandidates.selected('{"selected":[0,0]}', 1), {0});
    expect(() => MemoryCandidates.selected('{"selected":["invented"]}', 1),
        throwsFormatException);
  });
  test(
      'book worker can refine, remembers matched queries only and expires without cross-chat access',
      () async {
    final agents = ReadingAgents(ttl: const Duration(milliseconds: 40));
    final inputs = <Json>[];
    Future<List<Json>> search(String scope, {bool invalid = false}) =>
        agents.select(
            scope: scope,
            query: 'start',
            lookup: (q) async => q == 'start'
                ? []
                : [
                    {'locator': 'real', 'excerpt': 'fact'}
                  ],
            decide: (s) async {
              final data = jsonDecode(s) as Json;
              inputs.add(data);
              return invalid
                  ? '{"select":[99]}'
                  : data['candidates'].isEmpty
                      ? '{"query":"found"}'
                      : '{"select":[1]}';
            },
            check: () {});
    expect((await search('A')).single['locator'], 'real');
    await search('A');
    expect(inputs.last['previousSearches'], ['found']);
    await search('B');
    expect(inputs.last['previousSearches'], isEmpty);
    expect(inputs.last['previousSources'], isEmpty);
    await expectLater(search('B', invalid: true), throwsFormatException);
    await Future.delayed(const Duration(milliseconds: 80));
    await search('A');
    expect(inputs.last['previousSearches'], isEmpty);
    agents.clear('A');
    agents.clear('B');
  });

  test('keeps task and ordered provenance, never old passage text', () async {
    final agents = ReadingAgents();
    final inputs = <Json>[];
    var call = 0;
    Future<List<Json>> lookup(String term) async => [
          {
            'bookKey': 'book',
            'chapter': '第二节',
            'locator': 'pdf:4',
            'excerpt': '$term fresh text'
          },
          {
            'bookKey': 'book',
            'chapter': '第一节',
            'locator': 'pdf:2',
            'excerpt': '$term other text'
          },
        ];
    Future<String> decide(String input) async {
      final data = jsonDecode(input) as Json;
      inputs.add(data);
      call++;
      return call == 1 ? '{"select":[2,1]}' : '{"select":[1]}';
    }

    final first = await agents.select(
        scope: 'same-library/branch/model/sha/trail',
        query: 'first task',
        lookup: lookup,
        decide: decide,
        check: () {});
    expect(first.map((e) => e['locator']), ['pdf:2', 'pdf:4']);
    final second = await agents.select(
        scope: 'same-library/branch/model/sha/trail',
        query: 'follow-up',
        lookup: lookup,
        decide: decide,
        check: () {});
    expect(second.single['locator'], 'pdf:4');
    final previous = inputs.last['previousSources'] as List;
    expect(previous.map((e) => e['locator']), ['pdf:2', 'pdf:4']);
    expect(inputs.last['previousTask'], 'first task');
    expect(inputs.last['previousFollowUp'], 'first task');
    expect(jsonEncode(previous), isNot(contains('fresh text')));
    expect(jsonEncode(previous), isNot(contains('other text')));
    agents.clear('same-library/branch/model/sha/trail');
  });

  test('one-turn selections return evidence without saving any trail',
      () async {
    final agents = ReadingAgents();
    final inputs = <Json>[];
    final selected = await agents.select(
        scope: '',
        query: 'one turn',
        lookup: (_) async => [
              {
                'bookKey': 'other-book',
                'locator': 'epubcfi(/6/2)',
                'excerpt': 'fresh'
              }
            ],
        decide: (input) async {
          inputs.add(jsonDecode(input) as Json);
          return '{"select":[1]}';
        },
        check: () {});
    expect(selected.single['excerpt'], 'fresh');
    expect(inputs.single['previousSources'], isEmpty);
    expect(inputs.single['adjacentAllowed'], false);
  });

  test(
      'an adjacent follow-up re-reads a previous source and stores fresh evidence',
      () async {
    final agents = ReadingAgents();
    final inputs = <Json>[];
    var adjacentCalls = 0;
    Future<List<Json>> lookup(String term) async => [
          {
            'bookKey': 'book',
            'chapter': 'PDF page 8',
            'locator': 'pdf:8',
            'excerpt': 'old eight'
          },
          {
            'bookKey': 'book',
            'chapter': 'PDF page 9',
            'locator': 'pdf:9',
            'excerpt': 'old nine'
          },
        ];
    Future<String> decide(String input) async {
      final data = jsonDecode(input) as Json;
      inputs.add(data);
      return inputs.length == 1
          ? '{"select":[1,2]}'
          : '{"adjacent":{"source":2,"direction":"previous"}}';
    }

    await agents.select(
        scope: 'book-version-model-branch',
        query: 'experiment date',
        lookup: lookup,
        decide: decide,
        check: () {});
    final fresh = await agents.select(
        scope: 'book-version-model-branch',
        query: 'second result, previous page',
        lookup: lookup,
        decide: decide,
        check: () {},
        adjacent: (source, direction) async {
          adjacentCalls++;
          expect(source['locator'], 'pdf:9');
          expect(direction, -1);
          return {
            'bookKey': 'book',
            'chapter': 'PDF page 8',
            'locator': 'pdf:8',
            'excerpt': 'fresh eight'
          };
        });
    expect(adjacentCalls, 1);
    expect(fresh.single['excerpt'], 'fresh eight');
    expect(jsonEncode(inputs.last['previousSources']),
        isNot(contains('old eight')));
    expect(jsonEncode(inputs.last['previousSources']),
        isNot(contains('old nine')));
    agents.clear('book-version-model-branch');
  });

  test(
      'adjacent selection rejects an unknown source and is unavailable without a callback',
      () async {
    final agents = ReadingAgents();
    Future<List<Json>> lookup(String _) async => [
          {'bookKey': 'book', 'locator': 'pdf:1', 'excerpt': 'fresh'}
        ];
    await agents.select(
        scope: 'scope',
        query: 'first',
        lookup: lookup,
        decide: (_) async => '{"select":[1]}',
        check: () {});
    await expectLater(
        agents.select(
            scope: 'scope',
            query: 'follow',
            lookup: lookup,
            decide: (_) async =>
                '{"adjacent":{"source":2,"direction":"previous"}}',
            check: () {},
            adjacent: (_, __) async => null),
        throwsFormatException);
    await expectLater(
        agents.select(
            scope: 'scope',
            query: 'follow',
            lookup: lookup,
            decide: (_) async => '{"adjacent":{"source":1,"direction":"next"}}',
            check: () {}),
        throwsFormatException);
    agents.clear('scope');
  });

  test('authorization failure clears a saved trail before a later request',
      () async {
    final agents = ReadingAgents();
    final inputs = <Json>[];
    Future<List<Json>> lookup(String _) async => [
          {'bookKey': 'book', 'locator': 'pdf:1', 'excerpt': 'current'}
        ];
    Future<String> decide(String input) async {
      inputs.add(jsonDecode(input) as Json);
      return '{"select":[1]}';
    }

    await agents.select(
        scope: 'same-library/branch/model/sha/trail',
        query: 'first',
        lookup: lookup,
        decide: decide,
        check: () {});
    await expectLater(
        agents.select(
            scope: 'same-library/branch/model/sha/trail',
            query: 'disabled',
            lookup: lookup,
            decide: decide,
            check: () => throw StateError('permission revoked')),
        throwsStateError);
    await agents.select(
        scope: 'same-library/branch/model/sha/trail',
        query: 'reenabled with a fresh trail',
        lookup: lookup,
        decide: decide,
        check: () {});
    expect(inputs.last['previousSources'], isEmpty);
    agents.clear('same-library/branch/model/sha/trail');
  });

  test(
      'trail identity changes with library, branch, version, model and authorization',
      () {
    String key({
      String library = 'library-a',
      String branch = 'branch-a',
      String backend = 'book:one',
      String model = 'model-a',
      String revision = 'revision-a',
      String authorization = 'grant-a',
      String credentialFingerprint = 'secret-hash-a',
    }) =>
        ReadingAgents.scopeKey(
          libraryId: library,
          deviceId: 'device-a',
          sessionId: 'session-a',
          branch: branch,
          backend: backend,
          agentId: 'agent-a',
          baseUrl: 'https://worker.invalid',
          model: model,
          protocol: 'responses',
          authorization: authorization,
          sourceSha: 'sha-a',
          sourceRevision: revision,
          credentialFingerprint: credentialFingerprint,
        );

    final original = key();
    expect(key(library: 'library-b'), isNot(original));
    expect(key(branch: 'branch-b'), isNot(original));
    expect(key(backend: 'book:one:other-edition'), isNot(original));
    expect(key(model: 'model-b'), isNot(original));
    expect(key(revision: 'revision-b'), isNot(original));
    expect(key(authorization: 'fresh-grant'), isNot(original));
    expect(key(credentialFingerprint: 'secret-hash-b'), isNot(original));
  });

  test('web trails retain public provenance but not old snippets', () async {
    final agents = ReadingAgents();
    final inputs = <Json>[];
    Future<List<Json>> lookup(String term) async => [
          {
            'url': 'https://public.invalid/$term',
            'title': 'Public title',
            'snippet': 'private old snippet $term'
          }
        ];
    Future<String> decide(String input) async {
      inputs.add(jsonDecode(input) as Json);
      return '{"select":[1]}';
    }

    await agents.select(
        scope: 'web-scope',
        query: 'public topic',
        lookup: lookup,
        decide: decide,
        check: () {});
    await agents.select(
        scope: 'web-scope',
        query: 'follow-up topic',
        lookup: lookup,
        decide: decide,
        check: () {});
    expect(inputs.last['previousSources'], [
      {'id': 1, 'title': 'Public title', 'url': 'https://public.invalid/public topic'}
    ]);
    expect(inputs.last['adjacentAllowed'], false);
    expect(jsonEncode(inputs.last['previousSources']), isNot(contains('snippet')));
    agents.clear('web-scope');
  });
}
