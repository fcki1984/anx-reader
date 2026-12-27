import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/markdown/markdown_input.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late MarkdownInputController controller;
  late UndoHistoryController undo;

  Future<void> open(WidgetTester tester) async {
    controller = MarkdownInputController();
    undo = UndoHistoryController();
    addTearDown(controller.dispose);
    addTearDown(undo.dispose);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
        body: TextField(
          controller: controller,
          undoController: undo,
          maxLines: 5,
          decoration:
              InputDecoration(suffixIcon: MarkdownSourceButton(controller)),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  TextSpan rendered(WidgetTester tester) => tester
      .state<EditableTextState>(find.byType(EditableText))
      .buildTextSpan();

  TextStyle? format(WidgetTester tester, String part) => rendered(tester)
      .children!
      .cast<TextSpan>()
      .singleWhere((span) => span.text == part)
      .style;

  Future<void> type(WidgetTester tester, String text) async {
    for (final char in text.characters) {
      final current = controller.value;
      final range = current.selection;
      tester.testTextInput.updateEditingValue(TextEditingValue(
        text: current.text.replaceRange(range.start, range.end, char),
        selection: TextSelection.collapsed(offset: range.start + char.length),
      ));
      await tester.pump();
      expect(rendered(tester).toPlainText(), controller.value.text);
    }
  }

  testWidgets('switching back to formatting keeps Send immediately tappable',
      (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final input = MarkdownInputController()..text = '## C';
    addTearDown(input.dispose);
    String? sent;
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: Row(children: [
            Expanded(
              child: TextField(
                controller: input,
                decoration:
                    InputDecoration(suffixIcon: MarkdownSourceButton(input)),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.send),
              onPressed: () => sent = input.text,
            ),
          ]),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final send = find.byIcon(Icons.send);
    final original = tester.getCenter(send);
    final hint = L10n.of(tester.element(send)).aiInputPreviewHint;
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byTooltip('Show Markdown source'));
      await tester.pumpAndSettle();
      expect(find.text(hint), findsNothing);
      await tester.tap(find.byTooltip('Show Markdown formatting'));
      await tester.pumpAndSettle();
      expect(find.text(hint), findsOneWidget);
      expect(tester.getCenter(send), original);
      expect(send.hitTestable(), findsOneWidget);
      expect(tester.getBottomLeft(find.text(hint)).dy,
          lessThan(tester.getTopLeft(send).dy));
    }
    await tester.tap(send);
    expect(sent, '## C');
    await tester.pump(const Duration(seconds: 3));
    expect(find.text(hint), findsNothing);
  });

  testWidgets('clearing a sent heading also dismisses the formatting hint',
      (tester) async {
    await open(tester);
    controller.text = '## C';
    await tester.pumpAndSettle();
    final field = find.byType(TextField);
    final hint = L10n.of(tester.element(field)).aiInputPreviewHint;
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    await tester.tap(find.byTooltip('Show Markdown formatting'));
    await tester.pump();
    expect(find.text(hint), findsOneWidget);
    controller.clear();
    await tester.pump();
    expect(find.text(hint), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    expect(tester.takeException(), isNull);
    expect(controller.text, isEmpty);
    await tester.enterText(field, 'My next draft');
    await tester.pump();
    expect(controller.text, 'My next draft');
    expect(find.text(hint), findsNothing);
  });

  testWidgets('a heading is editable immediately, both modes share one draft',
      (tester) async {
    await open(tester);
    await tester.showKeyboard(find.byType(TextField));
    await type(tester, '# A');
    expect(rendered(tester).toPlainText(), 'A');
    expect(controller.selection.extentOffset, 1);
    expect(controller.text, '# A');
    final h1 = format(tester, 'A')!;
    expect(h1.fontWeight, FontWeight.bold);
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    expect(rendered(tester).toPlainText(), '# A');
    expect(controller.selection.extentOffset, 3);
    await tester.enterText(find.byType(TextField), '## B');
    await tester.tap(find.byTooltip('Show Markdown formatting'));
    await tester.pump();
    expect(rendered(tester).toPlainText(), 'B');
    final h2 = format(tester, 'B')!;
    expect(h2.fontSize, lessThan(h1.fontSize!));
    expect(h2.fontWeight, FontWeight.bold);
    controller.selection = const TextSelection(baseOffset: 1, extentOffset: 0);
    await type(tester, 'C');
    expect(controller.value.text, 'C');
    expect(controller.text, '## C');
    expect(format(tester, 'C')?.fontSize, h2.fontSize);
    await type(tester, '\n- **粗体** *斜体*\n> 引用 🐳\n1. 条目');
    expect(controller.text, '## C\n- **粗体** *斜体*\n> 引用 🐳\n1. 条目');
    expect(controller.value.text, 'C\n• 粗体 斜体\n│ 引用 🐳\n1. 条目');
    expect(format(tester, '•')?.color, isNotNull);
    expect(format(tester, '1.')?.color, isNotNull);
    expect(format(tester, '粗体')?.fontWeight, FontWeight.bold);
    expect(format(tester, '斜体')?.fontStyle, FontStyle.italic);
    expect(format(tester, ' 引用 🐳')?.fontStyle, FontStyle.italic);
  });

  testWidgets('code and escapes protect literal Markdown in both modes',
      (tester) async {
    await open(tester);
    const draft = '`# A`\n```md\n# A\n**literal**\n```\n'
        r'\# A \*plain\*'
        '\n## B';
    await tester.enterText(find.byType(TextField), draft);
    await tester.pump();
    expect(controller.text, draft);
    expect(rendered(tester).toPlainText(),
        '# A\n# A\n**literal**\n# A *plain*\nB');
    expect(format(tester, '# A')?.fontFamily, 'monospace');
    expect(format(tester, '# A\n**literal**')?.fontFamily, 'monospace');
    controller.toggleSource();
    await tester.pump();
    expect(rendered(tester).toPlainText(), draft);
    controller.toggleSource();
    await tester.pump();
    expect(controller.text, draft);
    expect(format(tester, 'B')?.fontWeight, FontWeight.bold);
  });

  testWidgets('a late formatting-view IME update keeps the source and caret',
      (tester) async {
    await open(tester);
    await tester.showKeyboard(find.byType(TextField));
    await type(tester, '# A');
    final drafts = <String>[];
    controller.onMarkdownChanged = drafts.add;
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    expect(controller.value.text, '# A');

    // The IME started suggesting words for A while it was still displayed
    // without the prefix. Its offsets belong to that previous view.
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'A',
      selection: TextSelection.collapsed(offset: 1),
      composing: TextRange(start: 0, end: 1),
    ));
    await tester.pump();
    expect(controller.text, '# A');
    expect(controller.value.text, '# A');
    expect(controller.selection.extentOffset, 3);
    expect(controller.value.composing, const TextRange(start: 2, end: 3));
    expect(tester.testTextInput.editingState?['text'], '# A');
    tester.testTextInput.enterText('A');
    await tester.pump();
    expect(controller.text, '# A');
    expect(controller.value.composing.isCollapsed, isTrue);
    expect(drafts, isEmpty);
  });

  testWidgets('a late source IME commit keeps one formatted heading',
      (tester) async {
    await open(tester);
    await tester.showKeyboard(find.byType(TextField));
    await type(tester, '# A');
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: '## B',
      selection: TextSelection.collapsed(offset: 4),
      composing: TextRange(start: 3, end: 4),
    ));
    await tester.pump();
    await tester.tap(find.byTooltip('Show Markdown formatting'));
    await tester.pump();
    expect(controller.value.composing, const TextRange(start: 0, end: 1));
    tester.testTextInput.enterText('## B');
    await tester.pump();
    expect(controller.text, '## B');
    expect(controller.value.text, 'B');
    expect(controller.selection.extentOffset, 1);
    expect(controller.value.composing.isCollapsed, isTrue);
    expect(tester.testTextInput.editingState?['text'], 'B');
    controller.selection = const TextSelection(baseOffset: 0, extentOffset: 1);
    await type(tester, 'C');
    expect(controller.text, '## C');
    expect(format(tester, 'C')!.fontWeight, FontWeight.bold);
  });

  testWidgets('a new selection or draft can replace a heading with its label',
      (tester) async {
    await open(tester);
    await tester.showKeyboard(find.byType(TextField));
    for (final newDraft in [false, true]) {
      controller.text = '# A';
      controller.selection = const TextSelection.collapsed(offset: 1);
      await tester.pump();
      await tester.tap(find.byTooltip('Show Markdown source'));
      await tester.pump();
      if (newDraft) {
        controller.clear();
      } else {
        controller.selection =
            const TextSelection(baseOffset: 0, extentOffset: 3);
      }
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: 'A',
        selection: TextSelection.collapsed(offset: 1),
        composing: TextRange(start: 0, end: 1),
      ));
      await tester.pump();
      expect(controller.text, 'A');
      expect(controller.value.composing, const TextRange(start: 0, end: 1));
      controller.toggleSource();
      await tester.pump();
    }
  });

  testWidgets('an ordinary update may remove the prefix without composing',
      (tester) async {
    await open(tester);
    await tester.showKeyboard(find.byType(TextField));
    await type(tester, '# A');
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    final drafts = <String>[];
    controller.onMarkdownChanged = drafts.add;
    tester.testTextInput.enterText('A');
    await tester.pump();
    expect(controller.text, 'A');
    expect(controller.selection.extentOffset, 1);
    expect(drafts, ['A']);
  });

  testWidgets('a composing edit at a different caret can remove the prefix',
      (tester) async {
    await open(tester);
    await tester.showKeyboard(find.byType(TextField));
    await type(tester, '# 甲乙');
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    expect(controller.selection.extentOffset, 4);
    const changed = TextEditingValue(
      text: '甲乙',
      selection: TextSelection.collapsed(offset: 1),
      composing: TextRange(start: 0, end: 1),
    );
    tester.testTextInput.updateEditingValue(changed);
    await tester.pump();
    expect(controller.text, '甲乙');
    expect(controller.sourceValue, changed);
  });

  testWidgets('Chinese composition, selection and keyboard survive toggling',
      (tester) async {
    await open(tester);
    await tester.showKeyboard(find.byType(TextField));
    const input = TextEditingValue(
      text: '🐳 **中文**',
      selection: TextSelection.collapsed(offset: 7),
      composing: TextRange(start: 5, end: 7),
    );
    tester.testTextInput.updateEditingValue(input);
    await tester.pump();
    expect(rendered(tester).toPlainText(), '🐳 中文');
    final bold = rendered(tester).children!.cast<TextSpan>().last;
    expect(bold.style?.fontWeight, FontWeight.bold);
    expect(
        bold.children!
            .cast<TextSpan>()
            .singleWhere((s) => s.text == '中文')
            .style
            ?.decoration,
        TextDecoration.underline);
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    expect(controller.value, input);
    expect(tester.testTextInput.hasAnyClients, isTrue);
    tester.testTextInput.updateEditingValue(input.copyWith(
        text: '🐳 **中文输入**',
        composing: TextRange.empty,
        selection: const TextSelection.collapsed(offset: 9)));
    await tester.pump();
    expect(controller.text, '🐳 **中文输入**');
    controller.toggleSource();
    await tester.pump();
    expect(controller.selection.extentOffset, 7);
    controller.selection = const TextSelection(baseOffset: 7, extentOffset: 3);
    final draft = controller.sourceValue;
    expect(draft.selection.textInside(draft.text), '中文输入');
    controller.clear();
    controller.sourceValue = draft;
    await tester.pump();
    expect(controller.selection,
        const TextSelection(baseOffset: 7, extentOffset: 3));
    expect(rendered(tester).toPlainText(), '🐳 中文输入');
  });

  testWidgets('copy follows the view, paste and undo preserve markup',
      (tester) async {
    await open(tester);
    String? clipboard;
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = call.arguments['text'] as String;
      }
      if (call.method == 'Clipboard.getData') return {'text': clipboard};
      if (call.method == 'Clipboard.hasStrings') {
        return {'value': clipboard != null};
      }
      return null;
    });
    const text = '读 **原文**';
    await tester.enterText(find.byType(TextField), text);
    await tester.pump(const Duration(seconds: 1));
    final editable = tester.state<EditableTextState>(find.byType(EditableText));
    controller.selection = const TextSelection(baseOffset: 2, extentOffset: 4);
    editable.copySelection(SelectionChangedCause.keyboard);
    await tester.pump();
    expect(clipboard, '原文');
    clipboard = '\n# 标题';
    controller.selection = const TextSelection.collapsed(offset: 4);
    await editable.pasteText(SelectionChangedCause.keyboard);
    await tester.pump(const Duration(seconds: 1));
    expect(controller.text, '$text\n# 标题');
    expect(controller.value.text, '读 原文\n标题');
    expect(controller.selection.extentOffset, controller.value.text.length);
    undo.undo();
    await tester.pump();
    expect(controller.text, text);
    expect(controller.value.text, '读 原文');
    undo.redo();
    await tester.pump();
    expect(controller.text, '$text\n# 标题');
    controller.toggleSource();
    await tester.pump();
    controller.selection = const TextSelection(baseOffset: 2, extentOffset: 8);
    editable.copySelection(SelectionChangedCause.keyboard);
    await tester.pump();
    expect(clipboard, '**原文**');
  });

  testWidgets(
      'draft callback includes formatting-only pastes but not programmatic changes',
      (tester) async {
    await open(tester);
    final drafts = <String>[];
    controller.onMarkdownChanged = drafts.add;
    controller.text = '## A';
    await tester.showKeyboard(find.byType(TextField));
    controller.selection = const TextSelection(baseOffset: 0, extentOffset: 1);
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: '# A',
      selection: TextSelection.collapsed(offset: 3),
    ));
    await tester.pump();
    expect(controller.value.text, 'A');
    expect(controller.text, '# A');
    expect(drafts, ['# A']);
    final draft = controller.sourceValue;
    controller.toggleSource();
    controller.toggleSource();
    controller.clear();
    controller.sourceValue = draft;
    controller.text = 'another draft';
    await tester.pump();
    expect(drafts, ['# A']);
  });

  testWidgets('undo and redo restore the draft across view changes',
      (tester) async {
    await open(tester);
    await tester.enterText(find.byType(TextField), '# A');
    await tester.pump(const Duration(seconds: 1));
    controller.toggleSource();
    await tester.pump();
    await tester.enterText(find.byType(TextField), '## B');
    await tester.pump(const Duration(seconds: 1));
    undo.undo();
    await tester.pump();
    expect(controller.text, '# A');
    expect(rendered(tester).toPlainText(), 'A');
    undo.redo();
    await tester.pump();
    expect(controller.text, '## B');
    expect(rendered(tester).toPlainText(), '## B');
  });

  testWidgets('edits retain surrounding text and keep delimiters balanced',
      (tester) async {
    await open(tester);
    await tester.showKeyboard(find.byType(TextField));
    controller.text = '前 **甲乙** 后';
    controller.selection = const TextSelection(baseOffset: 2, extentOffset: 4);
    await type(tester, '新');
    expect(controller.text, '前 **新** 后');
    controller.selection = const TextSelection(baseOffset: 2, extentOffset: 3);
    await tester.enterText(find.byType(TextField), '前  后');
    expect(controller.text, '前  后');
    controller.text = '甲\n## 乙';
    controller.selection = const TextSelection.collapsed(offset: 2);
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: '甲乙',
      selection: TextSelection.collapsed(offset: 1),
    ));
    await tester.pump();
    expect(controller.text, '甲乙');
    controller.text = 'A**A**A';
    controller.selection = const TextSelection.collapsed(offset: 2);
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'AA',
      selection: TextSelection.collapsed(offset: 1),
    ));
    await tester.pump();
    expect(controller.text, 'AA');
  });
}
