import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/user_prompt.dart';
import 'package:anx_reader/service/ai/tools/saved_prompt_tool.dart';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const sources = [
    BookPassage(text: '第一章介绍了造纸术的发明。', chapter: '甲', locator: '1'),
    BookPassage(text: '活字印刷术\n使用了可重复排版的字模。', chapter: '乙', locator: '2'),
  ];
  const claim = {'id': 2, 'text': '字模可以复用。', 'quote': '活字印刷术 使用了可重复排版的字模'};
  test('quoted claims match the named passage and link to it', () {
    final raw = jsonEncode({
      'claims': [claim]
    });
    final answer = checkBookAnswer('```json\n$raw\n```', sources);
    expect(answer.status, EvidenceStatus.supported);
    expect(answer.quotes[1], claim['quote']);
    expect(citationParts(answer.text, 2).last.index, 1);
    expect(checkBookAnswer('{"claims":[]}', sources).status,
        EvidenceStatus.insufficient);
    expect(bookQuestion('q', sources, 'zh'), contains('{"claims":[]}'));
  });

  test('a number alone, a forged quote or a bad item invalidates the response',
      () {
    for (final raw in [
      'Just guess [2]',
      '{}',
      '{"claims":null}',
      for (final bad in [
        {'id': 1},
        {'id': 0},
        {'id': 3},
        {'text': '[1]'},
        {'id': '2'},
        {'quote': '字模'},
        {'quote': '此书从未出现的整句引文'}
      ])
        jsonEncode({
          'claims': [
            claim,
            {...claim, ...bad}
          ]
        })
    ]) {
      final result = checkBookAnswer(raw, sources);
      expect(result.status, EvidenceStatus.invalid);
      expect(result.text, isEmpty);
      expect(result.quotes, isEmpty);
    }
  });

  group('opt-in templates', () {
    final first = UserPrompt(
        id: 'x',
        name: 'Shared',
        content: 'shared instructions',
        order: 0,
        createdAt: DateTime.utc(2025),
        updatedAt: DateTime.utc(2025),
        allowTool: true);
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      Prefs().userPrompts = [
        first,
        first.copyWith(
            id: 'y',
            name: 'Private name',
            content: 'Private contents',
            allowTool: false),
        first.copyWith(id: 'z', name: 'Disabled', enabled: false)
      ];
    });
    test('only authorized names are sent until the correct tool call',
        () async {
      final tool = SavedPromptTool();
      expect(tool.tool.description, contains('Shared'));
      for (final hidden in ['Private', 'Disabled', 'shared instructions']) {
        expect(tool.tool.description, isNot(contains(hidden)));
      }
      expect(await tool.tool.invoke({'number': 1}),
          contains('shared instructions'));
      for (final n in [0, 2, '1', null]) {
        expect(() => tool.run({'number': n}), throwsStateError);
      }
    });
    test(
        'edits, revocation and disabling the tool take effect during a request',
        () {
      final tool = SavedPromptTool();
      for (final updated in [
        first.copyWith(content: 'changed'),
        first.copyWith(allowTool: false),
        first.copyWith(enabled: false)
      ]) {
        Prefs().userPrompts = [updated];
        expect(() => tool.run({'number': 1}), throwsStateError);
      }
      Prefs().userPrompts = [first];
      Prefs().enabledAiToolIds = [];
      expect(() => tool.run({'number': 1}), throwsStateError);
    });
  });
}
