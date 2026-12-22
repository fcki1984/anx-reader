import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/service/ai/interactive_reply.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/ai/interactive_reply.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/mindmap_step_tile.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/study_cards_step_tile.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The reply itself remains usable Markdown for copy, history and older clients.
const String interactiveReplyPrompt = r'''
Use ordinary Markdown by default. When useful, mix prose with any of these fenced lists. Use the reader's language, an optional # title and one plain-text item per line. Only cite actual source numbers supplied for this answer, e.g. [1]. No HTML, scripts or JSON.
For selecting items to put in the next question:
```pick
# Choose topics
- Topic A
- Topic B
```
For comparing evidence (each line needs a citation):
```compare
- Passage: claim [1]
- My note: interpretation [2]
```
For an expandable mind map (two spaces per child level):
```mindmap
# Central idea
- Branch
  - Detail [1]
```
For flashcards or a quiz (question => answer):
```cards
- Question? => Answer [1]
```
These are local display formats. Do not call a tool to render them or claim that a selection was sent or saved.
''';

Widget _app(Widget child) => MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
          body:
              SingleChildScrollView(child: SizedBox(width: 280, child: child))),
    );

Future<void> showReply(WidgetTester tester, Widget content) async {
  await tester.pumpWidget(content);
  await tester.pumpAndSettle();
}

void main() {
  test('follow-up citations resolve against this turn’s returned passages', () {
    for (final run in ['results', 'recheck']) {
      final rows = File('test/fixtures/embedding_bench/reading_retry_$run.tsv')
          .readAsLinesSync()
          .skip(1)
          .map((row) => row.split('\t'))
          .toList();
      expect(rows, hasLength(8));
      for (final turn in [3, 6, 8]) {
        final row = rows[turn - 1];
        final returned = row[4].split(',');
        final cited = replyCitationNumbers(row[6].replaceAll(r'\n', '\n'));
        expect(returned, containsAll(row[5].split(',')), reason: row[2]);
        if (run == 'recheck' && turn == 3) {
          // A tool-call-shaped string is not a citation. The retrieved
          // passage remains available in the list of consulted sources.
          expect(cited, isEmpty);
        } else {
          expect(cited.map((n) => returned[n - 1]),
              unorderedEquals(row[5].split(',')),
              reason: row[2]);
        }
      }
    }
  });

  test('evidence numbers retain order and skip links and code', () {
    expect(
        replyCitationNumbers(
                '原文 [source:1] [Source 2] [来源：1] [來源：3] [出处: 4] [出處 5]')
            .toList(),
        [1, 2, 3, 4, 5]);
    expect(
        replyCitationNumbers('章节 [来源：一、河岸] [来源：1](url) [source:0] [source:2x]'),
        isEmpty);
    expect(replyCitationNumbers('查证 [4, 1][3， 6、1] 和 [2]。').toList(),
        [4, 1, 3, 6, 2]);
    expect(replyCitationNumbers('见 [来源：1（一、河岸）、2（第10章，议事）]'), {1, 2});
    expect(replyCitationNumbers('见 [1（页码）] [来源：1（节）2] [来源：1，2](url)'), isEmpty);
    expect(replyCitationNumbers(r'见 [1](url) ![4](url) \[5] `a[2]` [8]'), {8});
    expect(
        replyCitationNumbers('~~~dart\nx[2]\n~~~\n[1]\n```js\n[5]\n```\n[6]'),
        {1, 6});
    expect(replyCitationNumbers('```compare\n- A [1]\n- B [4]\n```\n[2]'),
        {1, 4, 2});
  });

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    await L10n.delegate.load(const Locale('en'));
  });

  testWidgets('remote images stay disabled in ordinary and mixed replies',
      (tester) async {
    const image = '![pixel](https://example.invalid/track)';
    for (final data in [image, '$image\n```pick\n- Item\n```\n$image']) {
      await showReply(tester, _app(InteractiveReply(data: data, fontSize: 16)));
      expect(find.byIcon(Icons.hide_image_outlined),
          data == image ? findsOneWidget : findsNWidgets(2));
      expect(find.byType(Image), findsNothing);
    }
  });

  test('legacy examples parse in order with mixed Markdown', () {
    final parts = parseInteractiveReply(interactiveReplyPrompt);
    expect(
        parts
            .where((p) => p.kind != ReplyBlockKind.markdown)
            .map((p) => p.kind),
        [
          ReplyBlockKind.pick,
          ReplyBlockKind.compare,
          ReplyBlockKind.mindmap,
          ReplyBlockKind.cards
        ]);
    expect(parts.first.body, contains('ordinary Markdown'));
    expect(parts.last.body, contains('local display'));
  });

  test(
      'ordinary code examples stay Markdown, malformed and partial lists stay readable',
      () {
    for (final fence in ['````', '~~~']) {
      final code = '$fence\n```pick\n- example\n```\n$fence';
      expect(parseInteractiveReply(code).single.kind, ReplyBlockKind.markdown);
    }
    for (final data in [
      '```pick\n- item',
      '```cards\n- item => \n```',
      '```mindmap\n- item\n    - skipped level\n```',
      '```compare\n- item [1,2,3,4,5,6,7,8,9]\n```',
      '```pick\n- item\n<script>bad()</script>\n```',
      '```pick\n${'- item\n' * 65}```',
    ]) {
      final part = parseInteractiveReply(data).single;
      expect(part.kind, ReplyBlockKind.text);
      expect(part.body, contains('item'));
    }
    expect(
        parseInteractiveReply('```pick\r\n- item\r\n```', isStreaming: true)
            .single
            .kind,
        ReplyBlockKind.text);
  });

  testWidgets('streamed or interrupted text does not activate actions',
      (tester) async {
    const data = '```pick\n- Item\n```';
    Widget reply(String value, {bool streaming = false}) =>
        _app(InteractiveReply(
          data: value,
          fontSize: 16,
          isStreaming: streaming,
          onPick: (_) => fail('Unexpected draft'),
        ));
    await showReply(tester, reply(data, streaming: true));
    expect(tester.widget<SelectableText>(find.byType(SelectableText)).data,
        '- Item');
    expect(find.byType(Checkbox), findsNothing);
    await showReply(tester, reply('```pick\n- Item'));
    expect(tester.widget<SelectableText>(find.byType(SelectableText)).data,
        '- Item');
    expect(find.byType(Checkbox), findsNothing);
    await showReply(tester, reply(data));
    expect(find.byType(Checkbox), findsOneWidget);
  });

  testWidgets(
      'only verified sources open and choices enter the draft once in reading order',
      (tester) async {
    final picked = <String>[];
    final cited = <int>[];
    Widget reply(String data) => _app(InteractiveReply(
        data: data,
        fontSize: 16,
        onPick: picked.add,
        onCite: cited.add,
        citationNumbers: const {1}));
    await showReply(tester, reply('''Intro
```compare
- Passage [1]
- Missing [2]
```
```pick
- First
- Second
- Third
```
**End**'''));
    expect(find.byType(StyledMarkdown), findsNWidgets(2));
    await tester.tap(find.text('[1]'));
    await tester.tap(find.text('Passage [1]'));
    await tester.tap(find.text('Missing [2]'));
    expect(cited, [1, 1]);
    expect(find.text('[2] Source unavailable'), findsOneWidget);
    await tester.tap(find.text('Third'));
    await tester.tap(find.byType(Checkbox).first);
    await tester.pump();
    expect(picked, isEmpty);
    await tester.ensureVisible(find.text('Add to next question'));
    await tester.tap(find.text('Add to next question'));
    expect(picked, ['First\nThird']);
    await showReply(tester, reply('```pick\n- Changed\n```'));
    expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
  });

  testWidgets('comparison marks uncited rows without disabling valid neighbors',
      (tester) async {
    final cited = <int>[];
    const data = '''```compare
- First [1]
- No proof
- Link [1](https://example.invalid)
- Code `[1]`
- Both [来源：1、2、99]
```''';
    await showReply(
        tester,
        _app(InteractiveReply(
            data: data,
            fontSize: 16,
            onCite: cited.add,
            citationNumbers: const {1, 2})));
    expect(find.text('No source cited'), findsNWidgets(3));
    expect(find.text('[99] Source unavailable'), findsOneWidget);
    expect(find.text('Compare sources'), findsOneWidget);
    for (final label in [
      'No proof',
      'Link [1](https://example.invalid)',
      'Code `[1]`',
      'Both [来源：1、2、99]'
    ]) {
      await tester.tap(find.text(label));
    }
    await tester.tap(find.text('[99] Source unavailable'));
    expect(cited, isEmpty);
    await tester.tap(find.text('First [1]'));
    await tester.tap(find.text('[2]'));
    expect(cited, [1, 2]);
  });

  testWidgets('a collapsed branch remains in the full graph and copy outline',
      (tester) async {
    await showReply(
        tester,
        _app(const InteractiveReply(
            data: '```mindmap\n# Topic\n- Branch\n  - Leaf\n- Other\n```',
            fontSize: 16)));
    await tester.tap(find.text('Branch'));
    await tester.pump();
    expect(find.text('Leaf'), findsNothing);
    expect(find.text('Other'), findsOneWidget);
    final actions = tester.widget<MindmapActions>(find.byType(MindmapActions));
    expect(actions.payload.outline, '- Branch\n  - Leaf\n- Other');
    expect(actions.payload.root.children.first.children.single.label, 'Leaf');
    await tester.tap(find.text('Fullscreen'));
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.text('Leaf'), findsOneWidget);
    navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Branch'));
    await tester.pump();
    expect(find.text('Leaf'), findsOneWidget);
  });

  testWidgets('flip, cite, master, and export a complete deck at phone width',
      (tester) async {
    final cited = <int>[];
    await showReply(
        tester,
        _app(InteractiveReply(
            data: '```cards\n# Quiz\n- A? => One [1]\n- B? => Two\n```',
            fontSize: 16,
            onCite: cited.add,
            citationNumbers: const {1})));
    expect(find.text('One [1]'), findsNothing);
    expect(find.text('[1]'), findsNothing);
    await tester.tap(find.text('Show Answer'));
    await tester.pump();
    expect(find.text('One [1]'), findsOneWidget);
    await tester.tap(find.text('[1]'));
    expect(cited, [1]);
    await tester.tap(find.text('Mastered'));
    await tester.pump();
    expect(find.text('B?'), findsOneWidget);
    expect(find.text('1/2 Mastered'), findsOneWidget);
    final deck = tester.widget<StudyCardDeck>(find.byType(StudyCardDeck)).deck;
    final copies = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copies.add(call.arguments['text'] as String);
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    AnxToast.fToast.init(tester.element(find.byType(StudyCardDeck)));
    for (final text in ['Copy Markdown', 'Copy Anki CSV']) {
      await tester.ensureVisible(find.text(text));
      await tester.tap(find.text(text));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    }
    expect(copies, [deck.toMarkdown(), deck.toAnkiCsv()]);
    expect(copies.last, contains('One [1]'));
    expect(copies.last, contains('Two'));
  });

  testWidgets('saved tool output still renders its original quiz and graph',
      (tester) async {
    await showReply(
        tester,
        _app(const Column(children: [
          StudyCardsStepTile(
              step: ParsedToolStep(
                  name: 'cards',
                  status: 'success',
                  output:
                      '{"data":{"title":"Saved","cards":[{"question":"Earlier?","answer":"Yes"}]}}')),
          MindmapStepTile(
              step: ParsedToolStep(
                  name: 'map',
                  status: 'success',
                  output:
                      '{"status":"ok","data":{"title":"Old map","root":{"id":"a","label":"Saved root","children":[{"id":"b","label":"B"},{"id":"c","label":"C"}]}}}')),
        ])));
    await tester.pumpAndSettle();
    expect(find.text('Earlier?'), findsOneWidget);
    expect(find.text('Saved root'), findsOneWidget);
    await tester.tap(find.text('Show Answer'));
    await tester.pump();
    expect(find.text('Yes'), findsOneWidget);
  });
}
