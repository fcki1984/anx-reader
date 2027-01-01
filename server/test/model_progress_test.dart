import 'dart:async';
import 'dart:convert';

import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'model_frames.dart';

const _question = [
  {'role': 'user', 'content': 'Question'}
];
const _headers = {'content-type': 'text/event-stream; charset=utf-8'};

Json _message(String text, String phase, [String? id]) => {
      'type': 'message',
      'role': 'assistant',
      'phase': phase,
      if (id != null) 'id': id,
      'content': [
        {'type': 'output_text', 'text': text}
      ],
    };

List<int> _sse(Json data) => utf8.encode('data: ${jsonEncode(data)}\n\n');

class _Session {
  final answer = StringBuffer();
  final frames = <Json>[];
  final events = <List<Json>>[];
  final queries = <String>[];
  int resets = 0;
  List<String> get timeline =>
      [for (final item in events.last) item['text'] ?? item['name']];

  Future<void> run(String protocol, http.Client client,
      {Map<String, ReaderTool>? tools,
      void Function(List<Json>)? notify}) async {
    addTearDown(client.close);
    await streamModel(client,
        provider: {
          'protocol': protocol,
          'model': 'fixture',
          'baseUrl': 'http://localhost'
        },
        messages: _question,
        chatTurn: true,
        promptCacheKey: 'cache-42',
        systemPrompt: '',
        onDelta: answer.write,
        onProgressReset: () {
          resets++;
          answer.clear();
        },
        onToolSteps: (snapshot) {
          events.add(snapshot);
          notify?.call(snapshot);
        },
        onQueryFailure: (name, args, _) =>
            queries.add('failed ${args['query']}'),
        onQueryRecovered: (name, args) => queries.add('done ${args['query']}'),
        tools: tools ??
            {
              for (final name in ['calculator', 'current_time'])
                name: ReaderTool.structured(
                    'read', {}, (_) async => {'result': 42})
            });
  }

  MockClient client(List<Json> responses) => MockClient((req) async {
        final obj = jsonDecode(utf8.decode(req.bodyBytes));
        frames.add(obj);
        expect(responses, isNotEmpty);
        return http.Response.bytes(
            utf8.encode(jsonEncode(responses.removeAt(0))), 200);
      });
}

void main() {
  for (final protocol in ['responses', 'anthropic', 'gemini', 'openai']) {
    test('$protocol preserves public progress order and hides private blocks',
        () async {
      final s = _Session();
      final frame = modelFrame(protocol,
          [toolCall('a', 'calculator'), toolCall('b', 'current_time')]);
      // A single provider response may alternate explanations and calls.
      const first = '查第一个问题。<thi', second = 'nk>PRIVATE</think>再查第二个。';
      const last = '两项查询完成后将汇总。';
      final Json payload = jsonDecode(jsonEncode(frame));
      List<dynamic>? list;
      switch (protocol) {
        case 'responses':
          list = payload['output'];
          list!.insert(0, _message(first, 'commentary'));
          list.insert(2, _message(second, 'commentary'));
          list.add(_message(last, 'commentary'));
          list.insert(0, {'type': 'reasoning', 'encrypted_content': 'OPAQUE'});
        case 'anthropic':
          list = payload['content'];
          list!.insert(0, {'type': 'text', 'text': first});
          list.insert(2, {'type': 'text', 'text': second});
          list.add({'type': 'text', 'text': last});
          list.insert(0, {
            'type': 'thinking',
            'thinking': 'PRIVATE',
            'signature': 'OPAQUE'
          });
        case 'gemini':
          list = payload['candidates'].first['content']['parts'];
          list!.insert(0, {'text': first});
          list.insert(2, {'text': second});
          list.add({'text': last});
          list.insert(0, {
            'thought': true,
            'text': 'PRIVATE',
            'thoughtSignature': 'OPAQUE'
          });
        default:
          final message = payload['choices'].first['message'];
          message['content'] = '查第一个问题。<think>PRIVATE</think>';
          message['reasoning_content'] = 'OPAQUE';
      }
      await s.run(protocol, s.client([payload, modelFrame(protocol, [])]));
      expect(s.answer.toString(), 'done');
      expect(s.frames.last['tools'], s.frames.first['tools']);
      expect(s.timeline, [
        '查第一个问题。',
        'calculator',
        if (protocol != 'openai') '再查第二个。',
        'current_time',
        if (protocol != 'openai') last
      ]);
      expect(jsonEncode(s.frames.last), contains('OPAQUE'));
      expect(jsonEncode(s.events), isNot(matches(RegExp('OPAQUE|PRIVATE'))));
    });
  }

  test('Gemini can omit args for a function with no required fields', () async {
    final s = _Session();
    final frame = modelFrame('gemini', [
      toolCall('clock', 'current_time'),
      toolCall('bad', 'current_time'),
      toolCall('missing', 'calculator'),
    ]);
    final parts = frame['candidates'].single['content']['parts'];
    parts[0]['functionCall'].remove('args');
    parts[1]['functionCall']['args'] = [];
    parts[2]['functionCall'].remove('args');
    var hits = 0;
    await s.run('gemini', s.client([frame, modelFrame('gemini', [])]), tools: {
      'current_time': ReaderTool.structured('clock', {
        'type': 'object',
        'properties': {
          'includeTimezone': {'type': 'boolean'}
        }
      }, (args) async {
        hits++;
        return {'empty': args.isEmpty};
      }),
      'calculator': ReaderTool.structured('math', {
        'type': 'object',
        'properties': {
          'expression': {'type': 'string'}
        },
        'required': ['expression']
      }, (args) async {
        hits++;
        return {'result': 42};
      }),
    });
    expect(hits, 1);
    expect(s.answer.toString(), 'done');
    final results = s.frames.last['contents'].last['parts'];
    expect(results[0]['functionResponse']['response'], {'empty': true});
    expect(results[1]['functionResponse']['response']['code'], 'tool_input');
    expect(results[2]['functionResponse']['response']['code'], 'tool_input');
    expect(s.events.last.map((e) => e['status']),
        ['success', 'skipped', 'skipped']);
  });

  test('commentary can precede a later tool request without disabling tools',
      () async {
    final s = _Session();
    await s.run(
        'responses',
        s.client([
          {
            'output': [_message('检查目录。', 'commentary', 'first')]
          },
          {
            'output': [toolCall('clock', 'current_time')]
          },
          {
            'output': [
              _message('已经核对。', 'commentary'),
              _message('回答正文。', 'final_answer')
            ]
          },
        ]));
    expect(s.answer.toString(), '回答正文。');
    expect(s.timeline, ['检查目录。', 'current_time', '已经核对。']);
    for (final frame in s.frames) {
      expect(frame['tools'], s.frames.first['tools']);
      expect(frame['prompt_cache_key'], 'cache-42');
    }
    expect(s.frames[1]['input'].last['phase'], 'commentary');
    expect(s.frames.last['input'].last['call_id'], 'clock');
  });

  test(
      'completed commentary appears before the final packet without duplication',
      () async {
    final s = _Session();
    final ready = Completer<void>();
    final c = MockClient.streaming((request, body) async {
      await body.drain<void>();
      final message = _message('核对原页。', 'commentary', 'msg1');
      Stream<List<int>> upstream() async* {
        yield _sse({
          'type': 'response.output_item.added',
          'item': {...message, 'content': []}
        });
        yield _sse({
          'type': 'response.output_text.delta',
          'item_id': 'msg1',
          'delta': '核对原页。'
        });
        yield _sse({'type': 'response.output_item.done', 'item': message});
        await ready.future.timeout(const Duration(seconds: 3));
        expect(s.answer.toString(), isEmpty);
        final finalMessage = _message('第十页。', 'final_answer', 'msg2');
        yield _sse({
          'type': 'response.output_item.added',
          'output_index': 1,
          'item': {...finalMessage, 'content': []}
        });
        yield _sse({
          'type': 'response.output_text.delta',
          'item_id': 'msg2',
          'delta': '第十页。'
        });
        // A gateway can omit the completed commentary from the last snapshot.
        yield _sse({
          'type': 'response.completed',
          'response': {
            'output': [finalMessage]
          }
        });
      }

      return http.StreamedResponse(upstream(), 200, headers: _headers);
    });
    await s.run('responses', c, notify: (steps) {
      if (!ready.isCompleted && steps.single['text'] == '核对原页。')
        ready.complete();
    });
    expect(s.answer.toString(), '第十页。');
    expect(s.timeline, ['核对原页。']);
    expect(s.events, hasLength(1));
  });

  test(
      'a late phase reclassifies streamed text and keeps only the final answer',
      () async {
    final s = _Session();
    final c = MockClient((req) async => http.Response.bytes([
          ..._sse({'type': 'response.output_text.delta', 'delta': '核对中。'}),
          ..._sse({
            'type': 'response.completed',
            'response': {
              'output': [
                _message('核对中。', 'commentary'),
                _message('核对完成。', 'final_answer')
              ]
            }
          })
        ], 200, headers: _headers));
    await s.run('responses', c);
    expect(s.resets, 1);
    expect(s.answer.toString(), '核对完成。');
    expect(s.timeline, ['核对中。']);
  });

  test('a replayable failure and its parallel recovery are deterministic',
      () async {
    for (final successFirst in [true, false]) {
      final s = _Session();
      final release = Completer<void>();
      var attempts = 0;
      final calls = [
        for (final id in ['a', 'b'])
          {...toolCall(id, 'search_web'), 'arguments': '{"query":"identical"}'}
      ];
      await s.run(
          'responses',
          s.client(
              [modelFrame('responses', calls), modelFrame('responses', [])]),
          tools: {
            'search_web': ReaderTool('search', 'query', (q) async {
              final first = ++attempts == 1;
              if (first) {
                await release.future;
              } else {
                release.complete();
              }
              if (first == successFirst) throw AiFailure('search_429');
              return {'results': []};
            })
          });
      expect(s.queries, ['failed identical', 'done identical']);
      expect(s.events.last.map((e) => e['status']),
          unorderedEquals(['success', 'failed']));
      expect(s.answer.toString(), 'done');
    }
  });
}
