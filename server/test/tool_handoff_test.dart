import 'dart:async';
import 'dart:convert';

import 'package:anx_cloud_server/services/cloud_services_config.dart'
    show ServicesChanged;
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/storage/book_outline.dart';
import 'package:anx_sync_core/chat_transcript.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'model_frames.dart';

const _question = '核对资料，继续调查未完成事项。';
const _system = 'SYSTEM-EXACT-PREFIX';
const _image = 'ONE-TURN-IMAGE';
const _hidden = 'PRIVATE-SIGNATURE';
const _memory = 'PRIVATE-MEMORY';
const _key = 'stable-key';

List _history(Json body) =>
    body['input'] ?? body['contents'] ?? body['messages'];
String _text(Map item) => item['content'] ?? item['parts'].single['text'];

class _Flow {
  _Flow(this.protocol);
  final String protocol;
  final main = <Json>[], compression = <Json>[], reports = <Json>[];
  final receipts = <List<Json>>[];
  final usage = ModelUsage();
  final answer = StringBuffer();
  int invocations = 0;
  int trimmed = 0;
  bool enabled = true;
  bool authorized = true;

  Future<void> run({
    int turns = 4,
    int threshold = 1,
    int limit = 40000,
    int material = 20000,
    int recent = 2,
    bool cached = false,
    bool image = false,
    bool progressOnly = false,
    bool sibling = false,
    bool paused = false,
    String question = _question,
    String? oldQuestion,
    String model = 'model-main',
    double? temperature,
    int? mainOutput = 256,
    int? summaryOutput = 256,
    Duration? timeout,
    int? Function(int request)? reportedInput,
    int? Function(int request)? reportedCache,
    http.Response? Function(Json request, bool summary)? intercept,
    String Function(int step)? evidence,
    String tool = 'search_notes',
    Json Function(int step)? result,
    FutureOr<Object> Function(Json request, int index)? summarize,
    Future<void>? abort,
  }) async {
    Json summaryFrame(String text) =>
        jsonDecode(jsonEncode(modelFrame(protocol, []))
            .replaceFirst('"done"', jsonEncode(text)));
    final client = MockClient((req) async {
      final body = jsonDecode(utf8.decode(req.bodyBytes)) as Json;
      final data = jsonEncode(body);
      final compressing = data.contains(toolCompactionPrompt);
      final rejected = intercept?.call(body, compressing);
      if (rejected != null) return rejected;
      if (compressing) {
        compression.add(body);
        final result = await summarize?.call(body, compression.length);
        if (result is http.Response) return result;
        final msg = result is Json
            ? result
            : summaryFrame(result as String? ?? '有效草稿-${compression.length}');
        msg['usage'] = {'input_tokens': 320, 'output_tokens': 27};
        return http.Response.bytes(utf8.encode(jsonEncode(msg)), 200);
      }
      main.add(body);
      final step = main.length;
      final terminal = step > turns;
      final calls = <Json>[
        if (!terminal && !(progressOnly && step == 1)) ...[
          {
            ...toolCall('read-$step', tool),
            'arguments': jsonEncode({'offset': step, 'secret': 'PRIVATE-ARGS'})
          },
          if (sibling && step == 1) toolCall('unavailable-sibling', 'unknown'),
        ]
      ];
      final reply = modelFrame(protocol, calls);
      if (!terminal) {
        final comment = '进度-$step';
        final secret = '$_hidden-$step';
        if (protocol == 'responses') {
          final output = reply['output'] as List;
          if (calls.isEmpty) output.clear();
          output.insert(0, {
            'type': 'message',
            'role': 'assistant',
            'phase': 'commentary',
            'content': [
              {'type': 'output_text', 'text': comment}
            ],
          });
          output.insert(0, {'type': 'reasoning', 'encrypted_content': secret});
          if (sibling && step == 1) {
            output.insert(3, {
              'type': 'message',
              'role': 'assistant',
              'phase': 'commentary',
              'content': [
                {'type': 'output_text', 'text': '调用之间的进度'}
              ],
            });
          }
        } else if (protocol == 'anthropic') {
          final content = reply['content'] as List;
          content.insert(0, {'type': 'text', 'text': comment});
          content.insert(0, {'type': 'thinking', 'signature': secret});
        } else if (protocol == 'gemini') {
          final parts = reply['candidates'].first['content']['parts'] as List;
          parts.first['thoughtSignature'] = secret;
          parts.insert(0, {'text': comment});
        } else {
          reply['choices'].first['message']['content'] = comment;
          reply['choices'].first['message']['reasoning_content'] = secret;
        }
      }
      final input = reportedInput == null ? 8000 : reportedInput(step);
      final hit =
          reportedCache == null ? (cached ? 7000 : null) : reportedCache(step);
      reply['usage'] = {
        if (input != null) 'input_tokens': input,
        'output_tokens': 61,
        if (hit != null) 'input_tokens_details': {'cached_tokens': hit}
      };
      return http.Response.bytes(utf8.encode(jsonEncode(reply)), 200);
    });
    addTearDown(client.close);
    await streamModel(
      client,
      provider: {
        'protocol': protocol,
        'model': model,
        'contextLimit': limit,
        'baseUrl': 'http://localhost/v1',
        if (mainOutput != null) 'maxTokens': mainOutput,
        if (temperature != null) 'temperature': temperature,
      },
      systemPrompt: _system,
      messages: [
        if (oldQuestion != null) ...[
          {'role': 'user', 'content': oldQuestion},
          {'role': 'assistant', 'content': '前一轮回答'},
        ],
        {'role': 'user', 'content': question}
      ],
      promptCacheKey: _key,
      usage: usage,
      memoryReferences: const {0: _memory},
      pinnedReferences: const {'PIN': -1},
      images: image ? [(mime: 'image/png', data: _image)] : [],
      allowed: () => authorized,
      abort: abort,
      chatTurn: true,
      tools: {
        tool: ReaderTool.structured('检索', {}, (params) async {
          final number = params['offset'] as int;
          invocations++;
          if (result != null) return result(number);
          return {
            'notes': [
              for (int i = 1; i <= 5; i++)
                {
                  'author': '读者想法',
                  'index': (number - 1) * 5 + i,
                  'chapter': '第 $number 章',
                  'bookTitle': '离线样本',
                  'noteKey': 'PRIVATE-KEY',
                  'excerpt': i == 5
                      ? evidence?.call(number) ??
                          '长结果-$number-${'甲' * 1700}末尾证据-$number'
                      : '依据-$number-$i'
                },
            ],
            'nextOffset': number + 1,
            'resumePart': number,
            'complete': false,
            'raw': 'PRIVATE-RAW',
          };
        }),
      },
      toolCompactionPolicy: () => enabled && !paused
          ? ToolCompactionPolicy(
              threshold: threshold,
              recent: recent,
              material: material,
              output: summaryOutput,
              timeout: timeout,
              question: question,
              report: reports.add,
            )
          : null,
      onToolSteps: receipts.add,
      onTrim: (count) => trimmed += count,
      onDelta: answer.write,
    );
  }
}

void main() {
  for (final protocol in ['openai', 'responses', 'anthropic', 'gemini']) {
    test(
        '$protocol incrementally rolls full evidence, preserving every recent pair and signature',
        () async {
      final flow = _Flow(protocol);
      await flow.run(sibling: true);
      expect(flow.answer.toString(), 'done');
      expect(flow.invocations, 4);
      expect(flow.main, hasLength(5));
      expect(flow.compression, hasLength(2));
      expect(flow.reports.last, containsPair('covered', 2));
      expect(flow.reports.last['retained'], 2);
      expect(flow.reports.last['usage']['requestCount'], 2);
      expect(flow.reports.last['usage']['outputTokens'], 54);
      expect(flow.usage.totals['requestCount'], 5);
      final first = jsonEncode(flow.compression.first);
      for (final expected in [
        _question,
        '进度-1',
        '依据-1-4',
        '末尾证据-1',
        'tool_denied',
        'resumePart'
      ]) {
        expect(first, contains(expected));
      }
      if (protocol == 'responses') {
        final transcript =
            jsonDecode(_text(_history(flow.compression.first).last));
        final events = transcript['steps'].first['events'] as List;
        expect(events.map((e) => e['name']), [
          'assistant_progress',
          'search_notes',
          'assistant_progress',
          'other'
        ]);
        expect(events[2]['text'], '调用之间的进度');
      }
      for (final req in flow.compression) {
        expect(req['tools'], isNull);
        expect(jsonEncode(req),
            isNot(matches(RegExp('PRIVATE|PIN|$_system|$_image'))));
      }
      final second = jsonEncode(flow.compression.last);
      expect(second, contains('有效草稿-1'));
      expect(second, contains('末尾证据-2'));
      expect(second, isNot(contains('末尾证据-1')));
      final sent = jsonEncode(flow.main.last);
      expect(sent, contains('有效草稿-2'));
      expect(sent, contains('other=tool_denied'));
      for (var index = 1; index <= 10; index++) {
        expect('[$index]'.allMatches(sent), hasLength(1));
      }
      expect(sent, isNot(contains('有效草稿-1')));
      for (final i in [1, 2, 3, 4]) {
        final keep = i > 2;
        expect(sent.contains('$_hidden-$i'), keep);
        expect(sent.contains('末尾证据-$i'), keep);
        expect('read-$i'.allMatches(sent), hasLength(keep ? 2 : 0));
      }
      expect(flow.receipts.last.where((e) => e['name'] == 'search_notes'),
          hasLength(4));
      expect(flow.receipts.last.where((e) => e['status'] == 'skipped'),
          hasLength(1));
      expect(jsonEncode(flow.reports),
          isNot(matches(RegExp('PRIVATE|依据|草稿|末尾证据'))));
    });

    test('$protocol reuses the measured warm prefix with execution disabled',
        () async {
      final flow = _Flow(protocol);
      await flow.run(turns: 3, cached: true);
      expect(flow.compression, hasLength(1));
      final fork = flow.compression.single;
      final prior = flow.main[2];
      expect(fork['tools'], prior['tools']);
      expect(_history(fork).take(_history(prior).length), _history(prior));
      expect(_text(_history(fork).last), contains('禁止调用工具'));
      if (protocol == 'gemini') {
        expect(fork['toolConfig']['functionCallingConfig']['mode'], 'NONE');
      } else {
        expect(fork['tool_choice'],
            protocol == 'anthropic' ? {'type': 'none'} : 'none');
      }
      if (protocol == 'responses') {
        expect(fork['prompt_cache_key'], _key);
        expect(fork['store'], isFalse);
        expect(fork, isNot(contains('instructions')));
        expect(_history(fork).where((m) => m['role'] == 'developer'),
            hasLength(1));
        expect(_history(fork).first['content'], _system);
      }
      expect(flow.reports.last['prefixRequests'], 1);
      expect(flow.invocations, 3);
      expect(flow.answer.toString(), 'done');
    });
  }

  test(
      'oversized single step rolls through every fragment including emoji and the last byte',
      () async {
    final flow = _Flow('responses');
    final content = '开始${'汉字🌙' * 3800}最后一行';
    await flow.run(
        turns: 1, limit: 3400, material: 740, evidence: (_) => content);
    expect(flow.answer.toString(), 'done');
    expect(flow.invocations, 1);
    expect(flow.compression.length, greaterThan(16));
    final fragments = <String>[];
    for (final req in flow.compression) {
      expect(
          estimateChatTokens(jsonEncode(req)), lessThanOrEqualTo(3400 - 256));
      final input = jsonDecode(_text(_history(req).last)) as Json;
      if (input['step'] == 1) fragments.add(input['fragment']);
    }
    final record = jsonDecode(fragments.join());
    expect(record['events'].last['notes'].last['excerpt'], content);
    expect(flow.reports.single['covered'], 1);
    expect(flow.reports.single['retained'], 0);
    expect(jsonEncode(flow.main.last), isNot(contains('最后一行')));
  });

  test('a failed fragment cannot publish the first half of a tool step',
      () async {
    final flow = _Flow('openai');
    await flow.run(
        turns: 3,
        material: 620,
        summarize: (body, n) =>
            n == 3 ? http.Response('secret upstream error', 503) : '暂存未完成');
    expect(flow.answer.toString(), 'done');
    expect(flow.reports.single['covered'], 0);
    expect(flow.reports.single['failed'], true);
    expect(flow.reports.single['retained'], 3);
    final finalRequest = jsonEncode(flow.main.last);
    expect(finalRequest, contains('末尾证据-1'));
    expect(finalRequest, isNot(contains('暂存未完成')));
    expect(finalRequest, isNot(contains('secret upstream error')));
  });

  test(
      'a failed summary only falls back to public evidence when the raw step cannot fit',
      () async {
    final flow = _Flow('responses');
    await flow.run(
        turns: 1,
        limit: 3400,
        material: 0,
        evidence: (_) => '证据起点${'原文' * 4800}证据末尾',
        summarize: (_, __) => http.Response('PRIVATE-error', 503));
    final receipt = flow.reports.single;
    expect(receipt['failed'], true);
    expect(receipt['covered'], 1);
    expect(receipt['summarized'], 0);
    expect(receipt['retained'], 0);
    final prompt = jsonEncode(flow.main.last);
    expect(prompt, contains('模型摘要未完成'));
    expect(prompt, contains('依据-1-4'));
    expect(prompt, contains('证据起点'));
    expect(prompt, isNot(matches(RegExp('PRIVATE-(RAW|KEY|ARGS|error)'))));
    expect(flow.answer.toString(), 'done');
    expect(flow.invocations, 1);
  });

  test(
      'a malicious summary tool call is never executed, original pairs survive',
      () async {
    final flow = _Flow('anthropic');
    await flow.run(
        turns: 3,
        summarize: (_, __) =>
            modelFrame('anthropic', [toolCall('injected', 'search_notes')]));
    expect(flow.invocations, 3);
    expect(flow.reports.single['failed'], true);
    expect(jsonEncode(flow.main.last), contains('末尾证据-1'));
    expect(flow.answer.toString(), 'done');
  });

  test('actual cache metadata does not authorize repeating a once-only image',
      () async {
    final flow = _Flow('gemini');
    await flow.run(turns: 3, cached: true, image: true);
    expect(flow.compression, hasLength(1));
    expect(jsonEncode(flow.compression), isNot(contains(_image)));
    expect(jsonEncode(flow.main.last), contains(_image));
    expect(flow.reports.single['prefixRequests'], isNull);
  });

  test(
      'a progress-only Responses step is summarized together with its public text',
      () async {
    final flow = _Flow('responses');
    await flow.run(progressOnly: true, turns: 3);
    expect(flow.invocations, 2);
    expect(jsonEncode(flow.compression.first), contains('进度-1'));
    expect(jsonEncode(flow.compression.first), isNot(contains(_hidden)));
    expect(flow.answer.toString(), 'done');
  });

  test('pausing before or during a summary cannot rewrite the original history',
      () async {
    for (final before in [true, false]) {
      final flow = _Flow('openai');
      await flow.run(
          turns: 3,
          paused: before,
          summarize: (_, __) {
            flow.enabled = false;
            return '绝不提交';
          });
      expect(flow.compression, hasLength(before ? 0 : 1));
      expect(flow.reports, isEmpty);
      expect(jsonEncode(flow.main.last), contains('末尾证据-1'));
      expect(jsonEncode(flow.main.last), isNot(contains('绝不提交')));
      expect(flow.answer.toString(), 'done');
    }
  });

  test('revocation while awaiting a summary stops the main request too',
      () async {
    final flow = _Flow('openai');
    await expectLater(
        flow.run(
            turns: 3,
            summarize: (_, __) {
              flow.authorized = false;
              return '不能使用';
            }),
        throwsA(isA<ServicesChanged>()));
    expect(flow.main, hasLength(3));
    expect(flow.reports, isEmpty);
    expect(flow.answer.toString(), isEmpty);
  });

  test(
      'a threshold uses only the last measured input plus this step, then updates retained count',
      () async {
    final flow = _Flow('responses');
    await flow.run(
      turns: 4,
      threshold: 10000,
      reportedInput: (n) => n == 3 ? 9000 : 500,
      reportedCache: (n) => n == 2 ? 300 : null,
    );
    expect(flow.compression, hasLength(1));
    expect(flow.compression.single['tools'], isNull,
        reason: 'an earlier hit does not prove a reusable prefix');
    expect(flow.reports.first['retained'], 2);
    expect(flow.reports.last['retained'], 3);
    expect(flow.reports.last['covered'], 1);
    expect(flow.answer.toString(), 'done');
  });

  test(
      'a failed summary keeps verbatim tool results if an older pair frees enough space',
      () async {
    final flow = _Flow('responses');
    await flow.run(
      turns: 1,
      oldQuestion: '旧问题' * 550,
      limit: 3400,
      summarize: (_, __) => http.Response('PRIVATE-error', 503),
    );
    expect(flow.compression, hasLength(1));
    expect(flow.trimmed, 2);
    expect(flow.reports.single['failed'], true);
    expect(flow.reports.single['covered'], 0);
    expect(flow.reports.single['retained'], 1);
    final finalTurn = jsonEncode(flow.main.last);
    expect(finalTurn, contains('末尾证据-1'));
    expect(finalTurn, isNot(contains('旧问题')));
    expect(finalTurn, isNot(contains('模型摘要未完成')));
  });

  test(
      'a later failed roll leaves the previous complete draft and uncompacted pairs',
      () async {
    final flow = _Flow('openai');
    await flow.run(
      summarize: (_, n) =>
          n == 2 ? http.Response('PRIVATE-error', 503) : '第一稿完成',
    );
    final sent = jsonEncode(flow.main.last);
    expect(sent, contains('第一稿完成'));
    for (final n in [2, 3, 4]) {
      expect('read-$n'.allMatches(sent), hasLength(2));
    }
    expect(flow.reports.last['covered'], 1);
    expect(flow.reports.last['summarized'], 1);
    expect(flow.reports.last['failed'], true);
    expect(flow.reports.last['retained'], 3);
    expect(flow.answer.toString(), 'done');
  });

  for (final protocol in ['openai', 'responses', 'anthropic', 'gemini']) {
    test(
        '$protocol preserves a real nested outline page, without operation IDs or hrefs',
        () async {
      final flow = _Flow(protocol);
      Json outline(int n) {
        final page = BookOutline([
          OutlineEntry('上页父标题-$n', 'PRIVATE-parent', 0, 0),
          OutlineEntry('卷一-$n', 'PRIVATE-vol', 1, .1),
          OutlineEntry('章节-$n', 'PRIVATE-chapter', 2, .2),
          OutlineEntry('子节-$n', 'PRIVATE-child', 3, .25),
          OutlineEntry('兄弟节-$n', 'PRIVATE-sibling', 2, .3),
          OutlineEntry('卷二-$n', 'PRIVATE-tail', 1, .5),
          OutlineEntry('下页章节-$n', 'PRIVATE-next', 1, .65),
        ], fallback: true)
            .page(1, 5);
        return {
          ...page,
          'currentLocation': {
            'title': '当前位置-$n',
            'percentage': .25,
            'href': 'PRIVATE-cfi',
          },
          'returned': 5,
          'hasMore': true,
          'bookKey': 'PRIVATE-book',
          'notice': 'Navigation only. No chapter text or citation numbers.',
        };
      }

      await flow.run(
        turns: 3,
        tool: 'current_book_toc',
        result: outline,
        summarize: (req, _) {
          final input = jsonDecode(_text(_history(req).last));
          final toc = input['steps'].single['events'].last['toc'] as List;
          final child = toc.first['children'].first['children'].single;
          return '导航到${toc.first['title']}下的${child['title']}';
        },
      );
      final raw = _text(_history(flow.compression.single).last);
      final data = jsonDecode(raw)['steps'].single['events'].last;
      final tree = data['toc'] as List;
      expect(tree.map((n) => n['title']), ['卷一-1', '卷二-1']);
      expect(tree.first['level'], 1);
      expect(tree.first['children'].map((n) => n['title']), ['章节-1', '兄弟节-1']);
      expect(tree.first['children'].first['children'].single, {
        'title': '子节-1',
        'level': 3,
        'formattedPercentage': '25.00%',
        'children': [],
      });
      expect(data['currentLocation'], {'title': '当前位置-1', 'percentage': .25});
      expect(data['source'], 'inferred headings');
      expect(data['totalEntries'], 7);
      expect(data['offset'], 1);
      expect(data['nextOffset'], 6);
      expect(data['hasMore'], true);
      expect(
          raw,
          isNot(matches(
              RegExp('PRIVATE|"href"|"parentId"|"id"|"bookKey"|上页父标题|下页章节'))));
      final last = jsonEncode(flow.main.last);
      expect(last, contains('导航到卷一-1下的子节-1'));
      expect(last, isNot(contains('兄弟节-1')));
      expect(last, contains('兄弟节-2'));
      expect(flow.reports.single['summarized'], 1);
      expect(flow.invocations, 3);
      expect(flow.answer.toString(), 'done');
    });

    test(
        '$protocol explicitly rejected tool selection switches to the same model without schemas for this turn',
        () async {
      final flow = _Flow(protocol);
      await flow.run(
        turns: 5,
        cached: true,
        summarize: (req, n) {
          if (n > 1) return '按公开资料完成摘要';
          if (protocol == 'openai')
            return http.Response('unsupported tool_choice', 400);
          if (protocol == 'anthropic')
            return http.Response('tool_choice is not supported.', 422);
          return http.Response(
              jsonEncode({
                'error': {
                  'param': protocol == 'gemini'
                      ? 'toolConfig.functionCallingConfig.mode'
                      : 'tool_choice',
                  'code': 'unsupported_parameter',
                },
              }),
              422);
        },
      );
      expect(flow.compression, hasLength(4));
      expect(flow.compression.first['tools'], isNotNull);
      for (final cold in flow.compression.skip(1)) {
        expect(cold['tools'], isNull);
        expect(cold['model'], flow.main.first['model']);
        expect(jsonEncode(cold), isNot(contains('PRIVATE')));
      }
      expect(flow.reports.last['prefixRequests'], 1);
      expect(flow.reports.last['requests'], 4);
      expect(flow.reports.last['summarized'], 3);
      expect(flow.reports.last['failed'], isNull);
      expect(flow.invocations, 5);
      expect(flow.answer.toString(), 'done');
    });
  }

  test(
      'a hostile warm completion cannot grant execution or request another summary this turn',
      () async {
    final flow = _Flow('responses');
    await flow.run(
      turns: 5,
      cached: true,
      summarize: (_, __) =>
          modelFrame('responses', [toolCall('never-run', 'search_notes')]),
    );
    expect(flow.compression.single['tool_choice'], 'none');
    expect(flow.invocations, 5);
    expect(flow.reports.last['prefixRequests'], 1);
    expect(flow.reports.last['requests'], 1);
    expect(flow.reports.last['failed'], true);
    expect(flow.reports.last['retained'], 5);
    expect(flow.answer.toString(), 'done');
  });

  test(
      'unknown model, bad endpoint and a different unsupported parameter block further summaries only',
      () async {
    for (final cached in [false, true]) {
      for (final (status, body) in [
        (404, 'Unknown model'),
        (405, 'Method not allowed'),
        (400, 'Unknown model when using tool_choice'),
        (
          422,
          '{"error":{"param":"model","message":"unsupported tool_choice"}}'
        ),
        (400, '{"error":{"code":"unsupported_value","param":"tools"}}'),
        (403, 'unsupported tool_choice'),
        (429, 'rate limit'),
        (503, 'server error'),
      ]) {
        final flow = _Flow('responses');
        await flow.run(
          turns: 5,
          cached: cached,
          summarize: (_, __) => http.Response(body, status),
        );
        expect(flow.compression, hasLength(1),
            reason: 'cache=$cached HTTP $status');
        expect(flow.main, hasLength(6));
        expect(flow.reports.last['requests'], 1);
        expect(flow.reports.last['covered'], 0);
        expect(flow.reports.last['retained'], 5);
        expect(flow.reports.last['failed'], true);
        expect(flow.reports.last['prefixRequests'], cached ? 1 : null);
        expect(flow.invocations, 5);
        final data = jsonEncode(flow.main.last);
        for (var n = 1; n <= 5; n++) {
          expect(data, contains('末尾证据-$n'));
          expect('read-$n'.allMatches(data), hasLength(2));
        }
        expect(flow.answer.toString(), 'done');
      }
    }
  });

  test(
      'a later hard-window fallback can still use receipts after summary service failure',
      () async {
    final flow = _Flow('responses');
    await flow.run(
      limit: 9200,
      turns: 5,
      cached: true,
      summarize: (_, __) => http.Response('Unknown model', 404),
    );
    expect(flow.compression, hasLength(1));
    expect(flow.reports.last['requests'], 1);
    expect(flow.reports.last['summarized'], 0);
    expect(flow.reports.last['covered'], greaterThan(0));
    expect(flow.reports.last['failed'], true);
    expect(jsonEncode(flow.main.last), contains('模型摘要未完成'));
    expect(jsonEncode(flow.main.last), contains('末尾证据-5'));
    expect(flow.invocations, 5);
    expect(flow.answer.toString(), 'done');
  });

  test(
      'an initially longer warm draft does not mark a later complete summary as failed',
      () async {
    final flow = _Flow('responses');
    await flow.run(
      recent: 1,
      turns: 4,
      cached: true,
      summaryOutput: 3100,
      summarize: (_, n) => n == 1 ? '较长草稿${'内容' * 1300}' : '已合并摘要-$n',
    );
    expect(flow.compression, hasLength(3));
    expect(flow.reports.first['covered'], 0);
    expect(flow.reports.first['retained'], 2);
    expect(flow.reports.first['notShorter'], 1);
    expect(flow.reports.first['failed'], isNull);
    expect(jsonEncode(flow.main[2]), contains('末尾证据-1'));
    expect(jsonEncode(flow.main[2]), isNot(contains('较长草稿')));
    final report = flow.reports.last;
    expect(report['covered'], 3);
    expect(report['summarized'], 3);
    expect(report['retained'], 1);
    expect(report['requests'], 3);
    expect(report['prefixRequests'], 3);
    expect(report['notShorter'], 1);
    expect(report['failed'], isNull);
    expect(jsonEncode(flow.main.last), contains('已合并摘要-3'));
    expect(flow.answer.toString(), 'done');
  });

  test(
      'a rejected input shrinks the pending fragment without replaying an accepted prefix',
      () async {
    final flow = _Flow('responses');
    final accepted = <String>[];
    var earlier = '', rejected = '';
    final source = '首行${'汉字🌙' * 1800}末行';
    await flow.run(
      turns: 1,
      limit: 3600,
      material: 1600,
      evidence: (_) => source,
      summarize: (req, n) {
        final body = _text(_history(req).last);
        final input = jsonDecode(body) as Json;
        if (n == 2) {
          rejected = body;
          return http.Response(
              '{"error":{"code":"context_length_exceeded"}}', 400);
        }
        if (n == 3) earlier = body;
        accepted.add(input['fragment']);
        return '草稿-$n';
      },
    );
    expect(earlier.length, lessThan(rejected.length));
    expect(earlier, contains('草稿-1'));
    expect(jsonDecode(accepted.join())['events'].last['notes'].last['excerpt'],
        source);
    expect(flow.reports.single['failed'], isNull);
    expect(flow.reports.single['summarized'], 1);
    expect(flow.answer.toString(), 'done');
  });

  test(
      'a paid stop, unavailable model or denied provider cannot cause a second warm request',
      () async {
    for (final status in [200, 401, 403, 429, 503]) {
      final flow = _Flow('openai');
      await flow.run(
        turns: 5,
        cached: true,
        summarize: (_, __) => status == 200
            ? {
                'choices': [
                  {
                    'finish_reason': 'length',
                    'message': {'content': '过期草稿'}
                  }
                ],
              }
            : http.Response('PRIVATE-error', status),
      );
      expect(flow.compression, hasLength(1));
      expect(flow.reports.last['failed'], true);
      expect(flow.reports.last['covered'], 0);
      expect(jsonEncode(flow.main.last), contains('末尾证据-1'));
      expect(jsonEncode(flow.main.last), isNot(contains('过期草稿')));
      expect(flow.answer.toString(), 'done');
    }
  });

  test(
      'explicitly rejected options remain absent across main, prefix and standalone calls',
      () async {
    for (final rejectInSummary in [true, false]) {
      for (final cached in [false, true]) {
        final flow = _Flow('responses');
        final dropped = <String>[];
        await flow.run(
          cached: cached,
          temperature: 0,
          intercept: (request, summary) {
            if (summary != rejectInSummary) return null;
            for (final key in ['prompt_cache_key', 'temperature']) {
              if (!request.containsKey(key)) continue;
              dropped.add(key);
              return http.Response('unsupported $key', 422);
            }
            return null;
          },
        );
        expect(dropped, ['prompt_cache_key', 'temperature']);
        for (final req in [flow.main.last, ...flow.compression]) {
          expect(req, isNot(contains('temperature')));
          expect(req, isNot(contains('prompt_cache_key')));
        }
        expect(flow.compression, hasLength(2));
        expect(flow.main, hasLength(5));
        expect(flow.invocations, 4);
        expect(flow.answer.toString(), 'done');
      }
    }
  });

  test(
      'long questions and large model options fit complete cold batches without splitting emoji',
      () async {
    final flow = _Flow('responses');
    final longQuestion = '问题🌙' * 400;
    final text = '依据🌙' * 1900;
    await flow.run(
      turns: 1,
      limit: 3600,
      material: 400,
      question: longQuestion,
      model: 'long-model-name-' + 'Z' * 3100,
      evidence: (_) => text,
    );
    final questions = StringBuffer(), evidence = StringBuffer();
    for (final req in flow.compression) {
      expect(
          estimateChatTokens(jsonEncode(req)), lessThanOrEqualTo(3600 - 256));
      final body = _text(_history(req).last);
      expect(body.length, lessThanOrEqualTo(400));
      final data = jsonDecode(body);
      if (data['field'] == 'question') {
        questions.write(data['fragment']);
      } else {
        evidence.write(data['fragment']);
      }
    }
    expect(questions.toString(), longQuestion);
    expect(
        jsonDecode(evidence.toString())['events'].last['notes'].last['excerpt'],
        text);
    expect(flow.reports.single['summarized'], 1);
    expect(flow.answer.toString(), 'done');
  });

  for (final protocol in ['openai', 'responses', 'anthropic', 'gemini']) {
    test(
        '$protocol preserves explicit zero and automatic generation while resuming a fully folded step',
        () async {
      final flow = _Flow(protocol);
      await flow.run(
          turns: 1,
          limit: 3200,
          mainOutput: null,
          summaryOutput: null,
          material: 0,
          temperature: 0,
          evidence: (_) => '正文🌙' * 1800);
      expect(flow.compression.length, greaterThan(1));
      for (final req in [...flow.main, ...flow.compression]) {
        final config = req['generationConfig'] ?? req;
        expect(config['temperature'], 0);
        if (protocol == 'anthropic') {
          expect(config['max_tokens'], greaterThan(0));
          expect(config['max_tokens'] + estimateChatTokens(jsonEncode(req)),
              lessThanOrEqualTo(3200));
        } else {
          for (final field in [
            'max_tokens',
            'max_completion_tokens',
            'max_output_tokens',
            'maxOutputTokens'
          ]) {
            expect(config[field], isNull);
          }
        }
      }
      expect(_history(flow.main.last).last['role'], 'user');
      expect(flow.reports.single['covered'], 1);
      expect(flow.reports.single['retained'], 0);
      expect(flow.answer.toString(), 'done');
    });
  }

  test('public source URLs are deduplicated across successive model drafts',
      () async {
    const url = 'https://example.org/evidence';
    final flow = _Flow('responses');
    await flow.run(
      tool: 'search_web',
      result: (step) => {
        'results': [
          for (final link in [url, url, 'https://example.org/$step'])
            {
              'url': link,
              'title': '公开网页',
              'snippet': '引用材料-$step${'来源' * 450}',
            },
        ],
      },
    );
    final draft = _history(flow.main.last)
        .where(
            (m) => m['role'] == 'assistant' && jsonEncode(m).contains('结果摘要'))
        .single;
    final text = _text(draft);
    for (final link in [
      url,
      'https://example.org/1',
      'https://example.org/2'
    ]) {
      expect(link.allMatches(text), hasLength(1));
    }
    expect(text, isNot(contains('引用材料-')));
    expect(jsonEncode(flow.reports), isNot(contains('example.org')));
    expect(flow.reports.last['evidenceOutsideWindow'], isNull);
  });

  test(
      'a URL larger than the context remains on the receipt with an explicit lookup note',
      () async {
    for (final fail in [true, false]) {
      final url = 'https://example.org/${'x' * 13400}';
      final flow = _Flow('openai');
      await flow.run(
        turns: 1,
        limit: 3100,
        material: 0,
        tool: 'search_web',
        result: (_) => {
          'results': [
            {'url': url, 'title': '公开网页', 'snippet': '重要发现'},
          ],
        },
        summarize: (_, n) =>
            fail ? http.Response('PRIVATE-error', 503) : '工作摘要-$n',
      );
      final sent = jsonEncode(flow.main.last);
      expect(sent, contains('本轮工具过程查阅'));
      expect(sent, isNot(contains('https://example.org/')));
      expect(sent.contains('模型摘要未完成'), fail);
      expect(jsonEncode(flow.receipts.last), contains(url));
      expect(flow.reports.single['evidenceOutsideWindow'], true);
      expect(flow.reports.single['summarized'], fail ? 0 : 1);
      expect(flow.reports.single['covered'], 1);
      expect(flow.answer.toString(), 'done');
    }
  });

  test('a confirmation is never lost even when the draft omits it', () async {
    final flow = _Flow('openai');
    await flow.run(
      tool: 'create_book_note',
      result: (step) => {
        'requiresConfirmation': true,
        'detail': 'PRIVATE-pending-draft-$step-${'甲' * 1500}',
      },
    );
    expect(
        jsonEncode(flow.compression), isNot(contains('PRIVATE-pending-draft')));
    final sent = jsonEncode(flow.main.last);
    expect('create_book_note=待确认'.allMatches(sent), hasLength(1));
    expect(sent, isNot(contains('PRIVATE-pending-draft-1')));
    expect(flow.invocations, 4);
  });

  test(
      'a timed-out summary cannot overwrite the answer when its response arrives late',
      () async {
    final flow = _Flow('openai');
    final late = Completer<Object>();
    await flow.run(
      turns: 3,
      timeout: const Duration(milliseconds: 15),
      summarize: (_, __) => late.future,
    );
    late.complete('不应提交过期草稿');
    await Future<void>.delayed(Duration.zero);
    expect(flow.reports.single['failed'], true);
    expect(flow.reports.single['requests'], 1);
    expect(flow.reports.single['summarized'], 0);
    expect(jsonEncode(flow.main.last), contains('末尾证据-1'));
    expect(jsonEncode(flow.main.last), isNot(contains('不应提交过期草稿')));
    expect(flow.answer.toString(), 'done');
  });

  test(
      'cancellation while awaiting a warm request suppresses fallback and main continuation',
      () async {
    final flow = _Flow('anthropic');
    final stop = Completer<void>();
    await expectLater(
      flow.run(
        turns: 3,
        cached: true,
        abort: stop.future,
        summarize: (_, __) async {
          stop.complete();
          await stop.future;
          return '禁止使用的过期草稿';
        },
      ),
      throwsA(isA<ServicesChanged>()),
    );
    expect(flow.compression, hasLength(1));
    expect(flow.reports, isEmpty);
    expect(flow.main, hasLength(3));
    expect(flow.answer.toString(), isEmpty);
  });

  test(
      'an impossible explicit summary budget cannot charge or interrupt an otherwise valid continuation',
      () async {
    final flow = _Flow('responses');
    await flow.run(
      turns: 3,
      mainOutput: 512,
      summaryOutput: 41000,
    );
    expect(flow.compression, isEmpty);
    expect(flow.reports.single['requests'], 0);
    expect(flow.reports.single['retained'], 3);
    expect(flow.reports.single['failed'], true);
    expect(flow.main.last['max_output_tokens'], 512);
    expect(flow.answer.toString(), 'done');
  });

  test(
      'a draft which still overflows the final request cannot displace the last recoverable evidence',
      () async {
    final flow = _Flow('responses');
    await flow.run(
      turns: 1,
      limit: 7600,
      material: 0,
      mainOutput: 5300,
      summaryOutput: 2300,
      evidence: (_) => '真实来源${'证' * 3100}',
      summarize: (_, __) => '过长草稿${'文' * 2200}',
    );
    expect(flow.reports.single['failed'], true);
    expect(flow.reports.single['covered'], 1);
    expect(flow.reports.single['summarized'], 0);
    expect(jsonEncode(flow.main.last), contains('真实来源'));
    expect(jsonEncode(flow.main.last), isNot(contains('过长草稿')));
    expect(flow.answer.toString(), 'done');
  });

  test(
      'reading coverage and aggregate totals survive compaction without private locators',
      () async {
    Future<Json> summarize(String tool, Json result) async {
      final flow = _Flow('openai');
      await flow.run(
        turns: 3,
        tool: tool,
        result: (_) => {
          ...result,
          'raw': 'PRIVATE-UNRECOGNIZED-${'甲' * 1700}',
        },
      );
      final material = _text(_history(flow.compression.single).last);
      expect(material, isNot(contains('PRIVATE')));
      return jsonDecode(material)['steps'].single['events'].last;
    }

    final chapter = await summarize('read_chapter', {
      'title': '章末',
      'content': '风🌊',
      'href': 'PRIVATE-locator',
      'offset': 2000,
      'totalCharacters': 3000,
      'nextOffset': 2002,
      'resumeOffset': 1000,
      'complete': false,
    });
    expect(chapter['characters'], 2);
    expect(chapter['totalCharacters'], 3000);
    expect(chapter['nextOffset'], 2002);
    expect(chapter['resumeOffset'], 1000);
    expect(chapter['complete'], false);
    final history = await summarize('reading_history', {
      'totalSeconds': 330,
      'activeBookSeconds': 200,
      'retainedSeconds': 130,
      'activeDays': 2,
      'matchedBooks': 1,
    });
    expect(history['activeBookSeconds'], 200);
    expect(history['retainedSeconds'], 130);
    expect(history['totalSeconds'], 330);
    final search = await summarize('search_book', {
      'indexStatus': 'limited',
      'indexComplete': false,
      'complete': false,
      'covered': 1,
      'total': 4,
      'matchedBooks': 2,
      'exact': true,
      'nextOffset': 2,
      'coverage': [
        {
          'bookKey': 'PRIVATE-one',
          'title': '同名',
          'hits': 1,
          'covered': 1,
          'keywords': 'current'
        },
        {
          'bookKey': 'PRIVATE-two',
          'title': '同名',
          'hits': 3,
          'covered': 0,
          'keywords': 'limited',
          'gapPages': 7
        }
      ],
      'agentSearches': [
        {
          'query': 'PRIVATE-query',
          'nextOffset': 3,
          'complete': false,
          'coverage': [
            {'bookKey': 'PRIVATE-one', 'title': '另一本', 'hits': 5, 'covered': 0},
          ]
        },
      ],
    });
    expect(search['covered'], 1);
    expect(search['matchedBooks'], 2);
    expect(search['indexComplete'], false);
    expect(search['coverage'].last['gapPages'], 7);
    expect(search['coverage'].last['keywords'], 'limited');
    expect(search['agentSearches'].single['nextOffset'], 3);
    expect(search['agentSearches'].single['coverage'].single['hits'], 5);
  });

  test(
      'shelf handoff keeps cabinet names, series and empty memberships without write IDs',
      () async {
    final flow = _Flow('openai');
    await flow.run(
      turns: 3,
      tool: 'bookshelf_lookup',
      result: (_) => {
        'cabinets': [
          {
            'cabinetId': 'PRIVATE-c1',
            'name': '收藏',
            'shelf': 'comic',
            'folders': [
              {'seriesId': 'PRIVATE-empty', 'name': '待整理', 'bookCount': 0}
            ],
            'bookCount': 0
          },
        ],
        'results': [
          {
            'bookKey': 'PRIVATE-md5',
            'title': '图鉴',
            'groupName': '工具书',
            'cabinets': [
              {
                'name': '参考',
                'seriesName': '自然',
                'seriesId': 'PRIVATE-s1',
                'cabinetId': 'PRIVATE-c2'
              },
            ],
          },
          {'title': '未分类', 'cabinets': []},
        ],
        'raw': 'PRIVATE-UNRECOGNIZED-${'甲' * 1700}',
      },
    );
    final material = _text(_history(flow.compression.single).last);
    final event = jsonDecode(material)['steps'].single['events'].last;
    expect(event['cabinets'].single, {
      'name': '收藏',
      'shelf': 'comic',
      'bookCount': 0,
      'folders': [
        {'name': '待整理', 'bookCount': 0}
      ],
    });
    expect(event['results'].first['groupName'], '工具书');
    expect(event['results'].first['cabinets'].single,
        {'name': '参考', 'seriesName': '自然'});
    expect(event['results'].last['cabinets'], isEmpty);
    expect(material, isNot(contains('PRIVATE')));
  });
  test(
      'metadata, pagination and empty replacement facts survive without exposing operational IDs',
      () async {
    final flow = _Flow('openai');
    await flow.run(
      turns: 3,
      tool: 'search_chat_metadata',
      result: (n) => {
        'items': [
          {
            'id': 'PRIVATE-ID',
            'title': '原文会话-$n',
            'archived': true,
            'updatedAtMs': 42,
            'tags': <dynamic>['讨论', '复习'],
          },
        ],
        'hasMore': true,
        'nextOffset': 99,
        'raw': 'PRIVATE-UNRECOGNIZED-${'甲' * 1700}',
      },
    );
    final data = jsonEncode(flow.compression.single);
    expect(data, contains('讨论'));
    expect(data, contains('复习'));
    expect(data, contains('archived'));
    expect(data, contains('updatedAtMs'));
    expect(data, contains('nextOffset'));
    expect(data, isNot(contains('PRIVATE')));
    final rules = _Flow('openai');
    await rules.run(
      turns: 3,
      tool: 'list_cleanup_rules',
      result: (_) => {
        'items': [
          {
            'id': 'PRIVATE-rule',
            'find': '页眉',
            'replacement': '',
            'regex': false
          },
        ],
        'raw': 'PRIVATE-UNRECOGNIZED-${'甲' * 1700}',
      },
    );
    final material = _text(_history(rules.compression.single).last);
    final entry =
        jsonDecode(material)['steps'].single['events'].last['items'].single;
    expect(entry, {'find': '页眉', 'replacement': '', 'regex': false});
  });
  test(
      'authorized in-turn message summaries keep only visible text and the fields to continue reading',
      () async {
    final flow = _Flow('openai');
    await flow.run(
      turns: 3,
      tool: 'search_chat_messages',
      result: (n) => {
        'items': [
          {
            'sessionId': 'chat-$n',
            'messageId': 'answer-$n',
            'answerId': 'answer-$n',
            'role': 'assistant',
            'title': '历史讨论',
            'turn': 4,
            'version': 2,
            'revision': 22,
            'text': '公开证据-$n${'甲' * 1600}本页结尾',
            'textOffset': 4,
            'nextTextOffset': 1611,
            'textComplete': false,
            'bookKey': 'PRIVATE-book',
            'reasoningContent': 'PRIVATE-think',
          },
          {
            'sessionId': 'chat-$n',
            'messageId': 'user-$n',
            'role': 'user',
            'title': '历史讨论',
            'turn': 4,
            'version': 1,
            'start': 2,
            'end': 4,
            'pre': '前文',
            'match': '命中',
            'post': '后文',
            'text': 'PRIVATE-hidden',
            'raw': 'PRIVATE-internal'
          }
        ],
        'nextOffset': 2,
        'complete': false,
        'query': 'PRIVATE-query',
      },
    );
    final source =
        jsonDecode(_text(_history(flow.compression.single).last))['steps']
            .single['events']
            .last;
    expect(source['items'].first['text'], endsWith('本页结尾'));
    expect(source['items'].first['nextTextOffset'], 1611);
    expect(source['items'].first['messageId'], 'answer-1');
    expect(source['items'].first['sessionId'], 'chat-1');
    expect(source['items'].first['version'], 2);
    expect(source['items'].last['match'], '命中');
    expect(source['items'].last['start'], 2);
    expect(source['nextOffset'], 2);
    expect(source['details'], isNull);
    expect(jsonEncode(source), isNot(contains('PRIVATE')));
    expect(jsonEncode(source), isNot(contains('answerId')));
    final summary = _history(flow.main.last)
        .where((m) =>
            m['role'] == 'assistant' &&
            m['content'] is String &&
            m['content'].startsWith('本轮前'))
        .first;
    expect(summary['content'], contains('"sessionId":"chat-1"'));
    expect(summary['content'], contains('"messageId":"answer-1"'));
    expect(summary['content'], contains('"nextTextOffset":1611'));
    expect(summary['content'], isNot(contains('PRIVATE')));
    final cards = jsonEncode(flow.receipts);
    expect(cards, isNot(contains('公开证据')));
    expect(cards, isNot(contains('本页结尾')));
    expect(cards, isNot(contains('PRIVATE-think')));
  });
}
