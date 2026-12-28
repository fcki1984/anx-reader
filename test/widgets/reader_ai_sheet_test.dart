import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:anx_reader/widgets/ai/chat_citation_picker.dart';
import 'package:anx_reader/widgets/ai/chat_scroll.dart';
import 'package:anx_reader/widgets/ai/conversation_drawer.dart';
import 'package:anx_reader/widgets/reading_page/reader_keyboard.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _EmptyHistory extends StateNotifier<AsyncValue<List<AiChatHistoryEntry>>>
    implements AiHistoryNotifier {
  _EmptyHistory() : super(const AsyncData([]));

  @override
  AiChatHistoryEntry? findById(String id) => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(() async {
    await L10n.delegate.load(const Locale('en'));
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    final root = await Directory.systemTemp.createTemp('reader-chat-sheet-');
    testDocumentsPathOverride = root.path;
    addTearDown(() async {
      testDocumentsPathOverride = null;
      ReaderKeyboard.motion.value = null;
      await root.delete(recursive: true);
    });
  });

  Future<Rect> showDesktopChat(WidgetTester t, VoidCallback onClose) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1024, 800);
    addTearDown(t.view.reset);
    final book = Book.mock();
    await t.pumpWidget(ProviderScope(
        overrides: [
          aiHistoryProvider.overrideWith((ref) => _EmptyHistory()),
          conversationBooksProvider
              .overrideWith((ref) async => ConversationBooks([book])),
        ],
        child: const MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: Locale('en'),
            home: Scaffold(
                resizeToAvoidBottomInset: false, body: Text('Book')))));
    await t.pumpAndSettle();
    final source = find.text('Book');
    final original = t.getRect(source);
    showReaderSheet<void>(
      context: t.element(source),
      isScrollControlled: true,
      useSafeArea: true,
      enableDrag: false,
      builder: (_) => ReaderPanel(
        avoidKeyboard: false,
        child: AiChatStream(
            bookId: book.id, bookTitle: book.title, readerBook: book),
      ),
    ).then((_) => onClose());
    await t.pumpAndSettle();
    return original;
  }

  testWidgets(
      'Windows keeps the chat height and draft on first Escape, second closes',
      (t) async {
    var closes = 0;
    final original = await showDesktopChat(t, () => closes++);
    final source = find.text('Book');
    final grip = find.byKey(const ValueKey('reader-panel-grip'));
    final chat = find.byType(AiChatStream);
    final state = t.state<AiChatStreamState>(chat);
    final field = find.byType(TextField);
    final editor = t.widget<EditableText>(find.byType(EditableText));
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    await t.pumpAndSettle();
    final button = FocusManager.instance.primaryFocus;
    expect(button?.context?.findAncestorWidgetOfExactType<AiChatStream>(),
        isNotNull);
    expect(editor.focusNode.hasPrimaryFocus, isFalse);
    expect(t.getTopLeft(grip).dy, 400);

    const draft = 'A saved thought\nAnother line\nMore text';
    await t.tap(field);
    await t.pumpAndSettle();
    expect(editor.focusNode.hasPrimaryFocus, isTrue);
    expect(t.getTopLeft(grip).dy, 400);
    await t.enterText(field, draft);
    await t.pumpAndSettle();
    expect(t.view.viewInsets.bottom, 0);
    expect(t.getTopLeft(grip).dy, 400);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(closes, 0);
    expect(t.state<AiChatStreamState>(chat), same(state));
    expect(state.inputController.text, draft);
    expect(editor.focusNode.hasFocus, isFalse);
    expect(t.getTopLeft(grip).dy, 400);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(closes, 1);
    expect(chat, findsNothing);
    expect(find.byType(ReaderPanel), findsNothing);
    expect(find.byType(AnimatedModalBarrier), findsNothing);
    expect(t.getRect(source), original);
    expect(t.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  for (final reduced in [false, true]) {
    testWidgets(
        'Windows Escape respects chat menus and drawers, reduced=$reduced',
        (t) async {
      final platform = t.binding.platformDispatcher;
      addTearDown(platform.clearAccessibilityFeaturesTestValue);
      platform.accessibilityFeaturesTestValue =
          FakeAccessibilityFeatures(disableAnimations: reduced);
      var closes = 0;
      await showDesktopChat(t, () => closes++);
      final grip = find.byKey(const ValueKey('reader-panel-grip'));
      final state = t.state<AiChatStreamState>(find.byType(AiChatStream));
      final field = find.byType(TextField);
      const draft = 'A draft in a separate editor';
      await t.enterText(field, draft);
      await t.pumpAndSettle();
      final editor = t.state<EditableTextState>(find.byType(EditableText));
      expect(editor.showToolbar(), isTrue);
      await t.pumpAndSettle();
      expect(editor.selectionOverlay?.toolbarIsVisible, isTrue);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(editor.selectionOverlay?.toolbarIsVisible, isFalse);
      expect(editor.widget.focusNode.hasPrimaryFocus, isTrue);
      expect(t.getTopLeft(grip).dy, 400);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(t.getTopLeft(grip).dy, 400);

      final history = find.byIcon(Icons.forum_outlined);
      await t.tap(history);
      await t.pumpAndSettle();
      final drawer = find.byType(ConversationDrawer);
      expect(drawer, findsOneWidget);
      await t.enterText(find.descendant(of: drawer, matching: field), 'Other');
      await t.pumpAndSettle();
      expect(t.getTopLeft(grip).dy, 400);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(drawer, findsNothing);
      expect(closes, 0);
      expect(state.inputController.text, draft);

      // Escape on a regular button can close the panel directly.
      final button = Focus.of(t.element(history));
      button.requestFocus();
      await t.pumpAndSettle();
      expect(button.hasPrimaryFocus, isTrue);
      expect(t.getTopLeft(grip).dy, 400);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(closes, 1);
      expect(find.byType(ReaderPanel), findsNothing);
      expect(t.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }

  for (final (pdf, compact) in [(false, false), (true, false), (false, true)]) {
    testWidgets(
        'Reader chat keeps the selected line, draft, caret and quote through Back, PDF=$pdf, compact=$compact',
        (t) async {
      final book = Book.mock();
      const quote = 'A selected line near the foot of the page';
      const draft = 'A draft\nLine 2\nLine 3\nLine 4\nLine 5\nLine 6\nLine 7';
      final size = compact ? const Size(640, 360) : const Size(400, 800);
      final upper = compact ? 180 : 322;
      final initial = compact ? 20.0 : 400.0;
      final keyboardTop = size.height - upper;
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = size;
      addTearDown(t.view.reset);
      final source = find.byKey(const ValueKey('source'));
      await t.pumpWidget(ProviderScope(
          overrides: [
            aiHistoryProvider.overrideWith((ref) => _EmptyHistory()),
            conversationBooksProvider
                .overrideWith((ref) async => ConversationBooks([book])),
          ],
          child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(compact ? 1.6 : 1)),
                child: child!),
            home: const Scaffold(
                resizeToAvoidBottomInset: false,
                body: Align(
                    alignment: Alignment.bottomCenter,
                    child: Text(quote, key: ValueKey('source')))),
          )));
      await t.pumpAndSettle();
      final original = t.getRect(source);
      final nav = Navigator.of(t.element(source));
      showReaderSheet<void>(
        context: t.element(source),
        isScrollControlled: true,
        useSafeArea: true,
        enableDrag: false,
        builder: (_) => ReaderPanel(
          avoidKeyboard: false,
          child: Padding(
            padding: EdgeInsets.only(top: pdf ? 0 : 8),
            child: AiChatStream(
              bookId: book.id,
              bookTitle: book.title,
              readerBook: book,
              initialQuoteContext: AiReadingQuoteContext(
                  selectedText: quote, bookId: book.id, bookTitle: book.title),
              onCaptureCurrentPage: pdf ? () async => null : null,
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final field = find.byType(TextField);
      final grip = find.byKey(const ValueKey('reader-panel-grip'));
      expect(t.getTopLeft(grip).dy, initial);
      expect(t.testTextInput.isVisible, isFalse);
      expect(field, findsOneWidget);
      final state = t.state<AiChatStreamState>(find.byType(AiChatStream));
      expect(find.text(quote), findsNWidgets(2));
      await t.enterText(field, draft);
      await t.pumpAndSettle();
      void expectCaretVisible(double limit) {
        final edit = t.state<EditableTextState>(find.byType(EditableText).last);
        final caret = edit.renderEditable
            .getLocalRectForCaret(TextPosition(offset: draft.length));
        final bottom = edit.renderEditable.localToGlobal(caret.bottomCenter);
        final top = edit.renderEditable.localToGlobal(caret.topCenter);
        final composer = t.getRect(find.byType(ComposerScrollView));
        expect(top.dy, greaterThanOrEqualTo(composer.top - .1),
            reason: 'Caret $top .. $bottom above $composer, keyboard $limit');
        expect(bottom.dy, inInclusiveRange(composer.top, limit + .1),
            reason: 'Caret $top .. $bottom below $composer, keyboard $limit');
      }

      expectCaretVisible(size.height);
      ReaderKeyboard.motion.value = (upper: upper, visible: null);
      var expanded = false;
      for (final fraction in [.05, .3, .65, 1.0, .72, .86, 1.0]) {
        if (fraction == 1) expanded = true;
        final height = upper * fraction;
        t.view.viewInsets = FakeViewPadding(bottom: height);
        await t.pump(const Duration(milliseconds: 16));
        expect(t.getTopLeft(grip).dy,
            closeTo(expanded ? 0 : initial * (1 - fraction), .1));
        expect(t.getBottomLeft(find.byType(ComposerScrollView)).dy,
            closeTo(size.height - height, .1));
        expect(t.getRect(source), original);
        expectCaretVisible(size.height - height);
        expect(state.inputController.text, draft);
        expect(t.takeException(), isNull);
      }
      ReaderKeyboard.motion.value = (upper: upper, visible: true);
      await t.pumpAndSettle();
      expectCaretVisible(keyboardTop);
      await t.binding.handlePopRoute();
      await t.pump();
      expect(t.testTextInput.isVisible, isFalse);
      ReaderKeyboard.motion.value = (upper: upper, visible: null);
      for (final fraction in [.83, .3, 0.0]) {
        final height = upper * fraction;
        t.view.viewInsets = FakeViewPadding(bottom: height);
        await t.pump(const Duration(milliseconds: 8));
        expect(t.getTopLeft(grip).dy, 0);
        expectCaretVisible(size.height - height);
        expect(t.getBottomLeft(find.byType(ComposerScrollView)).dy,
            closeTo(size.height - height, .1));
      }
      ReaderKeyboard.motion.value = (upper: upper, visible: false);
      await t.pumpAndSettle();
      expect(
          t.state<AiChatStreamState>(find.byType(AiChatStream)), same(state));
      expect(state.inputController.text, draft);
      expect(find.text(quote), findsNWidgets(2));
      if (!compact) {
        // A second reading tool sits above chat. Its first frame is already
        // close to its destination. Back must never drop the draft below it.
        await t.tap(find.byKey(const ValueKey('chat-add-references')));
        await t.pump();
        await t.pump(const Duration(milliseconds: 12));
        final picker = find.byType(CitationPicker);
        expect(picker, findsOneWidget);
        final y = t.getTopLeft(picker).dy;
        await t.pumpAndSettle();
        expect(y - t.getTopLeft(picker).dy, inInclusiveRange(0, 28));
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        expect(picker, findsNothing);
        expect(state.inputController.text, draft);

        const excerpt = 'Original text on this page';
        final closed = BookEvidenceView.preview(
          t.element(find.byType(AiChatStream)),
          const BookCitation(
              number: 1,
              locator: '1',
              digest: 'abc',
              chapter: 'Page 1',
              start: 0,
              end: 4,
              snapshot: excerpt),
          book: () async => throw StateError('A saved excerpt is sufficient'),
        );
        await t.pump();
        await t.pump(const Duration(milliseconds: 12));
        final evidence = find.text(excerpt);
        expect(evidence, findsOneWidget);
        final opening = t.getTopLeft(evidence).dy;
        await t.pumpAndSettle();
        expect(opening - t.getTopLeft(evidence).dy, inInclusiveRange(0, 28));
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        await closed;
        expect(evidence, findsNothing);
        expect(t.getTopLeft(grip).dy, 0);
        expect(state.inputController.text, draft);
        expect(find.text(quote), findsNWidgets(2));
        expect(t.getRect(source), original);
      }
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(nav.canPop(), isFalse);
      expect(find.byType(AiChatStream), findsNothing);
      expect(t.getRect(source), original);
      expect(t.takeException(), isNull);
    });
  }
}
