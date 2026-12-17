import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/ai/langchain_ai_config.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/reading_skill.dart';
import 'package:anx_reader/service/ai/responses_chat_model.dart';
import 'package:anx_reader/service/ai/tools/books_tags_list_tool.dart';
import 'package:anx_reader/service/ai/tools/chapter_content_by_href_tool.dart';
import 'package:anx_reader/service/ai/tools/current_chapter_content_tool.dart';
import 'package:anx_reader/service/ai/tools/load_reading_skill.dart';
import 'package:anx_reader/service/ai/tools/repository/chapter_content_repository.dart';
import 'package:anx_reader/service/ai/tools/repository/tag_repository.dart';
import 'package:anx_reader/service/ai/tools/tags_list_tool.dart';
import 'package:anx_reader/service/ai/tools/tool_selection.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain/langchain.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Ref extends Fake implements WidgetRef {}

typedef _Json = Map<String, dynamic>;

// Only the model's choice and final text are scripted. The Responses adapter,
// tool dispatch, history replay and skill loading run as in the application.
class _Replay {
  final requests = <_Json>[];
  final bytes = <int>[];

  Future<void> run(String query, List<Tool> tools, String name, _Json args,
      {int calls = 1, List<ChatMessage> history = const []}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final model = ResponsesChatModel(LangchainAiConfig(
        identifier: 'fixture',
        apiKey: 'fixture',
        model: 'test',
        baseUrl: 'http://127.0.0.1:${server.port}/v1'));
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      bytes.add(utf8.encode(raw).length);
      requests.add(jsonDecode(raw) as _Json);
      final n = requests.length;
      request.response.write(jsonEncode({
        'status': 'completed',
        'output': [
          if (n <= calls)
            {
              'type': 'function_call',
              'id': 'fc_$n',
              'call_id': 'call_$n',
              'name': name,
              'arguments': jsonEncode(args)
            }
          else
            {
              'type': 'message',
              'role': 'assistant',
              'content': [
                {'type': 'output_text', 'text': 'fixture-finished'}
              ]
            }
        ],
      }));
      await request.response.close();
    });
    try {
      final result = await CancelableLangchainRunner()
          .streamAgent(
            model: model,
            tools: tools,
            history: history,
            input: query,
            systemMessage: ChatMessage.system('reading assistant'),
            maxIterations: 4,
          )
          .last;
      expect(
          parseReasoningContent(result)
              .answerTimeline
              .map((e) => e.text ?? '')
              .join(),
          'fixture-finished');
      expect(result, isNot(contains("status='failed'")));
      expect(requests, hasLength(calls + 1));
      for (final (i, request) in requests.indexed) {
        final items = request['input'] as List;
        expect(items.where((x) => x['type'] == 'function_call_output'),
            hasLength(i));
        if (i > 0) expect(items.last['call_id'], 'call_$i');
      }
    } finally {
      model.close();
      await server.close(force: true);
    }
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({localSemanticKey: false});
    await Prefs().initPrefs();
  });
  test('compare retained and merged tool requests with one call or a repeat',
      () async {
    final ref = _Ref();
    const chapters = ChapterContentRepository();
    const tags = TagRepository();
    final pairs = [
      (
        CurrentChapterContentTool(ref, chapters).tool,
        ChapterContentByHrefTool(ref, chapters).tool,
        'read_chapter',
        [
          '总结这一章',
          '本章讲了什么',
          'Summarize this chapter',
          '第三章说了什么',
          'Read chapter 4',
          '下一章'
        ]
      ),
      (
        TagsListTool(tags).tool,
        BooksTagsListTool(tags).tool,
        'query_tags',
        ['所有标签', 'List all tags', '查看标签', '书籍标签', 'List tagged books', '书的标签']
      ),
    ];
    for (final (first, second, combined, questions) in pairs) {
      final tag = combined == 'query_tags';
      for (final merge in [false, true]) {
        for (final calls in [1, 2]) {
          var total = 0, budget = 0, executed = 0;
          for (final (index, query) in questions.indexed) {
            final specific = index >= 3;
            final expected = specific ? second : first;
            final selected = await selectTurnTools([first, second], query);
            expect(
                selected
                    .where((t) => t.name != 'discover_tools')
                    .map((t) => t.name),
                [expected.name],
                reason: query);
            final name = merge ? combined : expected.name;
            final args = <String, dynamic>{
              if (tag && merge) 'scope': specific ? 'books' : 'all',
              if (!tag && specific) 'href': 'chapter-$index.xhtml',
            };
            final tool = Tool.fromFunction<_Json, String>(
                name: name,
                description: !merge
                    ? expected.description
                    : tag
                        ? 'List tags or book assignments by scope.'
                        : 'Read current chapter or use a TOC href for a specific chapter.',
                inputJsonSchema: !merge
                    ? expected.inputJsonSchema
                    : {
                        'type': 'object',
                        'properties': {
                          if (tag)
                            'scope': {
                              'type': 'string',
                              'enum': ['all', 'books']
                            },
                          ...second.inputJsonSchema['properties'] as Map,
                        },
                        if (tag) 'required': ['scope'],
                      },
                getInputFromJson: (json) => json,
                func: (input) {
                  executed++;
                  expect(input, args);
                  return tag
                      ? (specific
                          ? '[{"bookId":7,"tags":["海岸"]}]'
                          : '[{"id":2,"name":"海岸"}]')
                      : '{"content":"潮位每天变化。"}';
                });
            final replay = _Replay();
            await replay.run(query, [tool], name, args, calls: calls);
            expect(
                (replay.requests.first['tools'] as List).single['name'], name);
            total += replay.bytes.reduce((a, b) => a + b);
            budget += AiContextWindow.toolCost([tool]);
          }
          expect(executed, 6 * calls);
          // ignore: avoid_print
          print(
              '$combined merge=$merge calls=$executed requests=${6 * (calls + 1)} bytes=$total schemaBudget=$budget');
        }
      }
    }
  });
  test('eight methods track corrections, a changed task and withdrawal',
      () async {
    const cases = {
      'inspection': [
        '《潮港》目录有盐税和船工。我只有十分钟，从哪读？',
        '我说错了，只剩三分钟，而且只关心船工。',
        '再纠正一下，手边只有前言。别虚构目录页码。',
        'structure',
        '现在分析前言和结尾怎样呼应。'
      ],
      'structure': [
        '河堤、集市、航线三节怎样串联？',
        '集市其实是附录，不能当第二节。',
        '再改一下，航线是开篇。按这个次序重看。',
        'inspection',
        '改成只给我一个预读起点。'
      ],
      'terms': [
        '“开放”是通行还是表决？',
        '原句写的是允许旁听，不是通行。',
        '还有一句明确不准投票，请修订。',
        'argument',
        '改问作者如何从旁听推出监督。'
      ],
      'argument': [
        '“增船能降价”的推理是什么？',
        '那句是船主反对者说的。',
        '我漏了“仅在淡季”，请保留范围。',
        'critique',
        '现在只评价淡季样本是否充分。'
      ],
      'comprehension': [
        '只考我一次，暂时别给标准答案。',
        '我先猜是水量增加。先别评对错，只提示方向。',
        '我想再试，不要用改写或例子暗示答案。',
        'terms',
        '结束自测。只解释“流量”与“水位”的区别。'
      ],
      'critique': [
        '只访了三家就说全岛增收，可信吗？',
        '应为三十家，不是三家。',
        '更正，三十家全在北岸，重新看代表性。',
        'argument',
        '先停下评价，只还原作者的前提。'
      ],
      'literary': [
        '她把灯放回窗前，是什么心情？',
        '放灯的是妹妹，别把叙述者当她。',
        '后文写的是熄灯，别直接断定盼归。',
        'structure',
        '改看开头和结尾两处灯的结构作用。'
      ],
      'syntopical': [
        '甲乙两书如何讨论潮汐？',
        '乙书引的是渔民的话，不是作者结论。',
        '再纠正，甲书只谈冬季。保留这个差异。',
        'literary',
        '先只细读甲书的“冬潮在叹气”。'
      ],
    };
    expect(cases.keys, unorderedEquals(ReadingSkill.values.map((s) => s.name)));
    for (final entry in cases.entries) {
      final history = <ChatMessage>[];
      final turns = entry.value;
      for (final i in [0, 1, 2, 4]) {
        final id = i == 4 ? turns[3] : entry.key;
        final loader = LoadReadingSkill();
        final replay = _Replay();
        await replay.run(
            turns[i], [loader.tool], LoadReadingSkill.id, {'skill': id},
            history: history);
        final before = replay.requests.first['input'] as List;
        expect(
            before.where((m) => m['role'] == 'user').map((m) => m['content']), [
          for (final m in history.whereType<HumanChatMessage>())
            m.contentAsString,
          turns[i]
        ]);
        expect(
            before.where((m) => m['type'] == 'function_call_output'), isEmpty);
        final after = replay.requests.last['input'] as List;
        final data = jsonDecode(after.last['output'])['data'];
        expect(data['skill'], id);
        final method = data['method'] as String;
        expect(method, ReadingSkill.values.byName(id).procedure);
        expect(method, contains('latest correction and scope'));
        if (id == 'comprehension') {
          expect(method, contains('ask one focused question and wait'));
          expect(method, contains('keep the answer hidden'));
          expect(method, contains('only when requested'));
        }
        history.addAll([
          ChatMessage.humanText(turns[i]),
          ChatMessage.ai('fixture-finished')
        ]);
      }
    }
    final open = LoadReadingSkill();
    Prefs().useReadingSkills = false;
    expect(() => open.run({'skill': 'comprehension'}), throwsStateError);
  });
}
