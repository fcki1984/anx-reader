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
    expect(u.totals,
        {'inputTokens': 80, 'outputTokens': 8, 'cacheReadTokens': 64});
    u.observe({
      'usage': {'prompt_tokens': 10}
    });
    u.finish();
    expect(u.totals, {'inputTokens': 90});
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
    await expectLater(search('B', invalid: true), throwsFormatException);
    await Future.delayed(const Duration(milliseconds: 80));
    await search('A');
    expect(inputs.last['previousSearches'], isEmpty);
    agents.clear('A');
    agents.clear('B');
  });
}
