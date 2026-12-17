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

  testWidgets(
      'styles headings, lists, quotes, emphasis and code without editing source',
      (tester) async {
    await open(tester);
    const draft =
        '\n# 标题\n\n- **粗体** *斜体*\n1. `a_b`\n> 引用 🐳\n```\n**literal**\n```\n';
    await tester.enterText(find.byType(TextField), draft);
    await tester.pump();
    final rich = rendered(tester);
    expect(rich.toPlainText(), draft);
    TextStyle? format(String text) => rich.children!
        .cast<TextSpan>()
        .singleWhere((s) => s.text == text)
        .style;
    expect(format(' 标题')?.fontWeight, FontWeight.bold);
    expect(format('-')?.color, isNotNull);
    expect(format('1.')?.color, isNotNull);
    expect(format('**粗体**')?.fontWeight, FontWeight.bold);
    expect(format('*斜体*')?.fontStyle, FontStyle.italic);
    expect(format(' 引用 🐳')?.fontStyle, FontStyle.italic);
    expect(format('`a_b`')?.fontFamily, 'monospace');
    expect(format('**literal**')?.fontFamily, 'monospace');
    controller.selection = const TextSelection(baseOffset: 4, extentOffset: 2);
    final before = controller.value;
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    expect(rendered(tester).text, draft);
    expect(controller.value, before);
    await tester.tap(find.byTooltip('Show Markdown formatting'));
    await tester.pump();
    expect(rendered(tester).toPlainText(), draft);
    expect(controller.value, before);
  });

  testWidgets(
      'Chinese composition, selection and the input connection survive toggling',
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
    expect(rendered(tester).toPlainText(), input.text);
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
    expect(controller.selection.extentOffset, 9);
  });

  testWidgets(
      'copy and paste retain markers and undo still works after a toggle',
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
    controller.selection =
        TextSelection(baseOffset: 2, extentOffset: text.length);
    editable.copySelection(SelectionChangedCause.keyboard);
    await tester.pump();
    expect(clipboard, '**原文**');
    controller.selection = TextSelection.collapsed(offset: text.length);
    await editable.pasteText(SelectionChangedCause.keyboard);
    await tester.pump(const Duration(seconds: 1));
    expect(controller.text, '$text**原文**');
    expect(controller.selection.extentOffset, controller.text.length);
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    undo.undo();
    await tester.pump();
    expect(controller.text, text);
    undo.redo();
    await tester.pump();
    expect(controller.text, '$text**原文**');
  });
}
