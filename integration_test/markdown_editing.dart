import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/service/ai/chat_turn.dart';
import 'package:anx_reader/service/ai/tools/visualization_tool.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/visualization_step_tile.dart';
import 'package:anx_reader/widgets/ai/interactive_reply.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:anx_reader/widgets/markdown/markdown_input.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HardwareKeyboard;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';

// Keep the normal chat composer, message stream and bubbles. No network or
// conversation history is needed for these input and rendering assertions.
class _LocalProviders extends AiProviders {
  @override
  List<AiProvider> build() => const [
        AiProvider(
            id: 'fixture',
            title: 'Local',
            url: 'https://reader.invalid',
            protocol: AiProtocol.openai,
            apiKeys: [AiApiKey(id: 'test', key: 'test-only')],
            model: 'fixture')
      ];
}

class _LocalChat extends AiChat {
  final sent = <String>[];

  @override
  Stream<List<ChatMessage>> sendMessageStream(
    String message,
    WidgetRef widgetRef,
    bool isRegenerate, {
    required AiScenario scenario,
    required AiRoute route,
    int? sourceQuestion,
    bool allowCompaction = false,
    Book? memoryBook,
    Set<String> selectedMemories = const {},
    Uint8List? imageBytes,
    int? bookId,
    String? bookTitle,
    ChatTurnSelection? turnSelection,
  }) async* {
    sent.add(message);
    yield [ChatMessage.humanText(message), ChatMessage.ai('**Confirmed**')];
  }
}

Widget _app(Widget body, {_LocalChat? chat}) => ProviderScope(
      overrides: [
        if (chat != null) aiChatProvider.overrideWith(() => chat),
        aiProvidersProvider.overrideWith(_LocalProviders.new),
      ],
      child: MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: body,
      ),
    );

Future<void> _waitFor(
    WidgetTester tester, bool Function() ready, String description,
    {String Function()? detail}) async {
  for (var i = 0; i < 100; i++) {
    await tester.pump(const Duration(milliseconds: 100));
    if (ready()) return;
  }
  final extra = detail?.call();
  fail(extra == null
      ? 'Timed out waiting for $description'
      : 'Timed out waiting for $description ($extra)');
}

Future<void> _capture(WidgetTester tester, String name) async {
  await tester.pumpAndSettle();
  debugPrint('ANX_MARKDOWN_SNAPSHOT $name');
  await tester.pump(const Duration(seconds: 1));
}

double _headingSize(WidgetTester tester, String label) {
  final span = tester
      .state<EditableTextState>(find.byType(EditableText))
      .buildTextSpan();
  expect(span.toPlainText(), label);
  final style = span.children!.cast<TextSpan>().single.style!;
  expect(style.fontWeight, FontWeight.bold);
  return style.fontSize!;
}

void registerMarkdownTest(Book Function() testBook) {
  for (final chatMode in [true, false]) {
    final entry = chatMode ? 'chat' : 'thought';
    testWidgets('Android Markdown in $entry', (tester) async {
      final prior = Prefs().enterSendsMessage;
      addTearDown(() => Prefs().enterSendsMessage = prior);
      final book = testBook();
      final field = find.byType(TextField);
      for (final mode in ['formatted', 'source', 'edited']) {
        Prefs().enterSendsMessage = mode == 'source';
        final chat = _LocalChat();
        final anchor = 'markdown-test-$mode';
        final quote = AiReadingQuoteContext(
            bookId: book.id,
            bookTitle: book.title,
            chapterTitle: 'Page 1',
            selectedText: 'Sample paragraph',
            cfi: anchor);
        await tester.pumpWidget(_app(
            chatMode
                ? const AiChatStream()
                : Scaffold(body: ThoughtSheet(book: book, quote: quote)),
            chat: chatMode ? chat : null));
        await _waitFor(
            tester, () => field.evaluate().isNotEmpty, '$entry input');
        await _waitFor(
            tester,
            () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
            'loaded $entry');
        if (chatMode) {
          chat.selectSessionRoute(
              AiRoute(providerId: 'fixture', model: 'fixture'));
          await tester.pump();
        }
        await tester.tap(field);
        await tester.pumpAndSettle();
        final input = tester.widget<TextField>(field).controller!
            as MarkdownInputController;
        final editable = tester.widget<EditableText>(find.byType(EditableText));
        expect(editable.focusNode.hasFocus, isTrue);
        final keyboard = HardwareKeyboard.instance;
        final view = View.of(tester.element(field));
        final toggle = find.byType(MarkdownSourceButton);
        const requireIme = bool.fromEnvironment('TEST_READER_MOTION');
        String editorState() =>
            'draft=${input.sourceValue}, value=${input.value}, '
            'source=${input.source}, focus=${editable.focusNode.hasFocus}, '
            'keys=${keyboard.logicalKeysPressed}, inset=${view.viewInsets.bottom}';

        // Gboard can keep the final word marked for suggestions indefinitely.
        // In these one-letter headings its range must be exactly the label,
        // in both the raw Markdown and the displayed text.
        bool matches(TextEditingValue value, String expected) =>
            value.text == expected &&
            value.selection.isCollapsed &&
            value.selection.extentOffset == expected.length &&
            (value.composing.isCollapsed ||
                value.composing ==
                    TextRange(
                        start: expected.length - 1, end: expected.length));

        Future<void> waitForHeading(String raw, String label,
            {required bool source}) async {
          (TextEditingValue, Rect, double)? previous;
          await _waitFor(tester, () {
            final visible = input.value;
            final inset = view.viewInsets.bottom;
            if (input.source != source ||
                !matches(input.sourceValue, raw) ||
                !matches(visible, source ? raw : label) ||
                input.sourceValue.composing.isCollapsed !=
                    visible.composing.isCollapsed ||
                !editable.focusNode.hasFocus ||
                keyboard.logicalKeysPressed.isNotEmpty ||
                (requireIme && inset <= 0) ||
                toggle.hitTestable().evaluate().isEmpty) {
              previous = null;
              return false;
            }
            // Key-down, key-up, IME updates and keyboard layout need not
            // arrive on the same frame. Check the actual tap position too.
            final current = (visible, tester.getRect(toggle), inset);
            final stable = previous == current;
            previous = current;
            return stable;
          }, '$entry $mode heading $raw (source=$source)', detail: editorState);
          debugPrint('Android Markdown $entry $mode $raw source=$source '
              'composing=${input.value.composing} inset=${view.viewInsets.bottom}');
        }

        expect(input.text, isEmpty);
        expect(input.source, isFalse);
        if (requireIme) {
          await _waitFor(tester, () => view.viewInsets.bottom > 0,
              '$entry $mode Android keyboard',
              detail: editorState);
        }
        // android_smoke_test.sh sends three separate Android key events.
        debugPrint('ANX_MARKDOWN_TYPE');
        await waitForHeading('# A', 'A', source: false);
        final h1 = _headingSize(tester, 'A');
        expect(toggle, findsOneWidget);
        expect(find.byIcon(Icons.preview_outlined), findsNothing);
        if (mode != 'formatted') {
          await tester.tap(toggle);
          await waitForHeading('# A', 'A', source: true);
          final sourceSpan = tester
              .state<EditableTextState>(find.byType(EditableText))
              .buildTextSpan();
          expect(sourceSpan.toPlainText(), '# A');
        }
        if (mode == 'edited') {
          // Select in the current view, then send real Android key events
          // only after the selection has reached the text input plugin.
          Future<void> replace(String action, String raw, String label,
              {required bool source}) async {
            final selection = TextSelection(
                baseOffset: 0, extentOffset: input.value.text.length);
            input.selection = selection;
            await tester.pumpAndSettle();
            await tester.pump(const Duration(milliseconds: 150));
            expect(input.selection, selection, reason: editorState());
            debugPrint('ANX_MARKDOWN_REPLACE_$action');
            await waitForHeading(raw, label, source: source);
          }

          await replace('SOURCE', '## B', 'B', source: true);
          await tester.tap(toggle);
          await waitForHeading('## B', 'B', source: false);
          final h2 = _headingSize(tester, 'B');
          expect(h2, lessThan(h1));
          await replace('FORMATTED', '## C', 'C', source: false);
          expect(_headingSize(tester, 'C'), h2);
        }
        final raw = mode == 'edited' ? '## C' : '# A';
        final shown = mode == 'edited' ? 'C' : 'A';
        if (mode != 'edited') await _capture(tester, '$entry-$mode');
        expect(input.text, raw, reason: editorState());
        expect(input.value.text, mode == 'source' ? raw : shown,
            reason: editorState());
        expect(editable.focusNode.hasFocus, isTrue);
        if (mode == 'source') {
          expect(editable.textInputAction, TextInputAction.send);
          await tester.testTextInput.receiveAction(TextInputAction.send);
        } else {
          expect(editable.textInputAction, TextInputAction.newline);
          if (mode == 'formatted') {
            debugPrint('ANX_MARKDOWN_NEWLINE');
            await _waitFor(
                tester, () => input.text == '# A\n', 'Enter adds a line',
                detail: editorState);
            expect(chat.sent, isEmpty);
          }
          await tester.tap(
              chatMode ? find.byIcon(Icons.send) : find.byType(FilledButton));
        }
        final published =
            find.byWidgetPredicate((w) => w is StyledMarkdown && w.data == raw);
        await _waitFor(tester, () => published.evaluate().isNotEmpty,
            '$entry $mode submission');
        await tester.pumpAndSettle();
        final rendered = tester
            .widgetList<RichText>(
              find.descendant(of: published, matching: find.byType(RichText)),
            )
            .map((rich) =>
                rich.text.toPlainText(includePlaceholders: false).trim())
            .toList();
        expect(rendered, contains(shown));
        expect(input.text, isEmpty,
            reason: '$entry $mode submitted $raw, editor=${input.value}');
        if (chatMode) {
          expect(chat.sent, [raw]);
          expect(find.text('Confirmed', findRichText: true), findsWidgets);
        }
        await _capture(tester, '$entry-$mode-sent');
        expect(input.text, isEmpty,
            reason: 'A late input update restored $entry $mode');
        await tester.pumpWidget(const SizedBox.shrink());
        if (!chatMode) {
          final saved = (await bookNoteDao.selectBookNotesByBookId(book.id,
                  includeThoughts: true, anchors: {anchor}))
              .single;
          expect(saved.readerNote, raw);
          // Replay a saved @AI response locally, without sending the passage.
          final reply = mode == 'edited'
              ? null
              : await bookNoteDao.addThought(
                  bookId: book.id,
                  cfi: anchor,
                  content: quote.selectedText!,
                  chapter: quote.chapterTitle!,
                  text: '**Confirmed**',
                  ai: true,
                  replyTo: saved.thoughtId,
                  expectedParent: saved);
          await tester.pumpWidget(
              _app(Scaffold(body: ThoughtSheet(book: book, quote: quote))));
          await _waitFor(tester, () => published.evaluate().isNotEmpty,
              'reopened $mode heading');
          expect(tester.widget<TextField>(field).controller!.text, isEmpty,
              reason: 'Sent $mode heading must not return as a saved draft');
          if (reply != null) {
            final response = find.text('Confirmed', findRichText: true);
            await _waitFor(tester, () => response.evaluate().isNotEmpty,
                'reopened AI reply');
            final branch =
                find.byKey(ValueKey('thought-branch-${saved.thoughtId}'));
            await tester.tap(branch);
            await tester.pumpAndSettle();
            expect(response, findsNothing);
            await tester.tap(branch);
            await tester.pumpAndSettle();
            expect(response, findsOneWidget);
          }
          await tester.pumpWidget(const SizedBox.shrink());
          if (reply != null) await bookNoteDao.changeThought(reply, null);
          await bookNoteDao.changeThought(saved, null);
        }
      }
      debugPrint(
          'Android Markdown: PASS $entry formatted, source and edited headings, Enter newline and send');
    });
  }

  testWidgets('Android interactive reply selection and flashcard',
      (tester) async {
    final chat = _LocalChat();
    await tester.pumpWidget(_app(const AiChatStream(), chat: chat));
    await tester.pumpAndSettle();
    chat.selectSessionRoute(AiRoute(providerId: 'fixture', model: 'fixture'));
    chat.restore([
      ChatMessage.humanText('Compare and quiz me'),
      ChatMessage.ai(
          '```pick\n- First\n- Second\n```\n```cards\n- Question => Answer\n- Next => Another\n```'),
    ]);
    await tester.pumpAndSettle();
    final l = L10n.of(tester.element(find.byType(InteractiveReply).first));
    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await tap(find.byType(Checkbox).first);
    expect(find.byType(InputChip), findsNothing);
    await tap(find.text(l.aiReplyPick));
    expect(find.byType(InputChip), findsOneWidget);
    expect(find.text('Answer'), findsNothing);
    await tap(find.text(l.aiStudyCardsShowAnswer));
    expect(find.text('Answer'), findsOneWidget);
    await _capture(tester, 'interactive');
    await tap(find.text(l.aiStudyCardsMastered));
    expect(find.text('Next'), findsOneWidget);
    expect(chat.sent, isEmpty);
    await tap(find.byIcon(Icons.send));
    expect(ChatCitation.parse(chat.sent.single).single.text, 'First');
    await tester.pumpWidget(const SizedBox.shrink());
    debugPrint(
        'Android interactive reply: PASS local selection, flip and mastery');
  });

  testWidgets('Android visualization confirms a draft without sending',
      (tester) async {
    final prefs = Prefs();
    final prior = prefs.prefs.getStringList('enabledAiTools');
    addTearDown(() async {
      if (prior == null) {
        await prefs.prefs.remove('enabledAiTools');
      } else {
        await prefs.prefs.setStringList('enabledAiTools', prior);
      }
    });
    prefs.enabledAiToolIds = [VisualizationTool.id];
    final chat = _LocalChat();
    await tester.pumpWidget(_app(const AiChatStream(), chat: chat));
    await tester.pumpAndSettle();
    chat.selectSessionRoute(AiRoute(providerId: 'fixture', model: 'fixture'));
    const input = {
      'title': 'Interest rates',
      'html':
          '''<button id="ask" style="position:fixed;left:20%;top:20%;width:60%;height:60%">What if rates rise?</button>
      <script>document.getElementById('ask').addEventListener('click', () =>
        openwebui.sendMessage('What if rates rise?'));</script>'''
    };
    final tool = VisualizationTool(chat.currentSessionId);
    final receipt = tool.serializeSuccess(tool.run(input));
    String encode(String text) =>
        Uri.encodeComponent(base64Encode(utf8.encode(text)));
    chat.restore([
      ChatMessage.humanText('What happens to bonds?'),
      ChatMessage.ai(
          "<tool-step name='${tool.name}' status='success' input_b64='${encode(jsonEncode(input))}' output_b64='${encode(jsonEncode(receipt))}'/>"
          "<reply text_b64='${encode('Try a different interest rate.')}'/>"),
    ]);
    await tester.pumpAndSettle();
    final card = find.byType(VisualizationStepTile);
    final l = L10n.of(tester.element(card));
    final editor = tester.widget<TextField>(find.byType(TextField)).controller!;
    editor.text = 'My draft';
    // TestWidgetsFlutterBinding clears lifecycleState after each test. The
    // viewer only handles drafts in a foreground app. Ask Android to produce
    // real pause and resume events before opening the offline view.
    debugPrint('ANX_VIEW_HOME initial=${tester.binding.lifecycleState}');
    for (final state in [AppLifecycleState.paused, AppLifecycleState.resumed]) {
      // Flutter does not deliver frames while the app is in the background.
      final timer = Stopwatch()..start();
      while (tester.binding.lifecycleState != state &&
          timer.elapsed < const Duration(seconds: 20)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(tester.binding.lifecycleState, state);
    }
    debugPrint('ANX_VIEW_RESUMED');
    final open = find.text(l.aiVisualizationOpen);
    await tester.ensureVisible(open);
    await tester.pumpAndSettle();
    await tester.tap(open);
    final surface = find.byKey(const ValueKey('visualization-surface'));
    await _waitFor(tester, () {
      if (find.text(l.aiVisualizationFallback).evaluate().isNotEmpty) {
        fail('The offline viewer entered its fallback state');
      }
      return surface.evaluate().isNotEmpty &&
          find.byType(LinearProgressIndicator).evaluate().isEmpty;
    }, 'the embedded offline visualization');
    await _capture(tester, 'visualization');

    // Use Android input to exercise a real, trusted click inside the WebView.
    for (final accept in [false, true]) {
      final center = tester.getCenter(surface) * tester.view.devicePixelRatio;
      // LiveTestWidgetsFlutterBinding normally drops real device taps.
      final previous = tester.binding.shouldPropagateDevicePointerEvents;
      tester.binding.shouldPropagateDevicePointerEvents = true;
      try {
        debugPrint('ANX_VIEW_TAP ${center.dx.round()} ${center.dy.round()}');
        await _waitFor(
            tester,
            () => find.text(l.aiVisualizationDraft).evaluate().isNotEmpty,
            'native confirmation');
      } finally {
        tester.binding.shouldPropagateDevicePointerEvents = previous;
      }
      await tester.pumpAndSettle();
      expect(find.text('What if rates rise?'), findsOneWidget);
      expect(editor.text, 'My draft');
      await tester
          .tap(find.text(accept ? l.aiVisualizationAdd : l.commonCancel));
      await tester.pumpAndSettle();
      expect(chat.sent, isEmpty);
      expect(
          editor.text, accept ? 'My draft\nWhat if rates rise?' : 'My draft');
    }
    debugPrint('Android visualization: PASS cancel, append and no send');
    expect(card, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
