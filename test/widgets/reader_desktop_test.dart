import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/enums/ai_chat_display_mode.dart';
import 'package:anx_reader/enums/ai_panel_position.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_context_menu.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_drawer.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_overlays.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reading_page.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_region_capture_overlay.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:anx_reader/widgets/reading_page/notes_widget.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:pdfrx/pdfrx.dart';
import 'pdf_motion_fixture.dart';
import 'reader_history_fixture.dart';

void main() {
  final fixture = PdfMotionFixture(page: 2, secondPage: '''
BT /F1 30 Tf 90 600 Td (ALPHA) Tj ET
BT /F1 30 Tf 90 400 Td (ALPHA) Tj ET
BT /F1 30 Tf 90 65 Td (LOW) Tj ET
''');
  final viewer = find.byType(PdfViewer);
  final thought = find.byType(ThoughtSheet);
  final drawer = find.byType(PdfDrawer);
  final notes = find.byType(ReadingNotes);
  final chat = find.byType(AiChatStream);
  final field = find.descendant(of: thought, matching: find.byType(TextField));
  final split = find.byKey(const ValueKey('reader-tool-divider'));
  final desktop = TargetPlatformVariant.only(TargetPlatform.windows);

  Future<PdfViewerController> open(WidgetTester t,
      {bool reduced = true, Size size = const Size(1440, 900)}) async {
    (await fixture.mountReader(t, size)).value = reduced;
    final book =
        fixture.book.copyWith(lastReadPosition: PdfLocator.encodePageCfi(2));
    Prefs().autoMarkSelection = false;
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    Prefs().aiPanelPosition = AiPanelPositionEnum.right;
    Prefs().savePdfConfigForBook(
        book.id, const PdfConfig(viewMode: PdfViewMode.horizontalScroll));
    navigatorKey.currentState!.push(ReaderRoute<void>(
        cover: null,
        paper: Colors.white,
        builder: (_) => PdfReadingPage(book: book, initialThemes: const [])));
    await t.pump();
    PdfViewerController c() => t.widget<PdfViewer>(viewer).controller!;
    await waitForPdf(
        t,
        () =>
            viewer.evaluate().isNotEmpty &&
            c().isReady &&
            c().pageNumber == 2 &&
            c().visibleRenderState.value == PdfVisibleRenderState.ready);
    await t.pump(const Duration(milliseconds: 400));
    await t.pump();
    return c();
  }

  Future<void> closeReader(WidgetTester t) async {
    await disposePdfReader(t);
    await settleReaderHistory(t);
  }

  Future<PdfContextMenuOverlay> selectText(
      WidgetTester t, PdfViewerController c, int index) async {
    final page = c.pages[1];
    final text =
        (await t.runAsync(() => page.loadStructuredText(ensureLoaded: true)))!;
    final fragment =
        text.fragments.where((f) => f.text.trim() == 'ALPHA').elementAt(index);
    final rect = fragment.bounds
        .toRectInDocument(page: page, pageRect: c.layout.pageLayouts[1]);
    final point = t
        .renderObject<RenderBox>(viewer)
        .localToGlobal(c.documentToLocal(rect.center));
    await t.longPressAt(point);
    final menu = find.byType(PdfContextMenuOverlay);
    await waitForPdf(t, () => menu.evaluate().isNotEmpty);
    final item = t.widget<PdfContextMenuOverlay>(menu);
    expect(item.selectedText, 'ALPHA');
    expect(PdfLocator.decodeSelectionAnchor(item.anchorCfi)!.startPage, 2);
    return item;
  }

  Future<String> select(
      WidgetTester t, PdfViewerController c, int index) async {
    final item = await selectText(t, c, index);
    final menu = find.byType(PdfContextMenuOverlay);
    await t.tap(find.descendant(
        of: menu, matching: find.text(L10n.of(t.element(menu)).thoughtWrite)));
    await t.pump();
    await waitForPdf(
        t,
        () =>
            thought.evaluate().isNotEmpty &&
            find
                .descendant(
                    of: thought,
                    matching: find.byType(CircularProgressIndicator))
                .evaluate()
                .isEmpty);
    expect(c.textSelectionDelegate.hasSelectedText, isFalse);
    expect(find.byType(ReaderPanel), findsNothing);
    return item.anchorCfi;
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.tap(f);
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    expect(t.takeException(), isNull);
  }

  Future<void> key(WidgetTester t, LogicalKeyboardKey key) async {
    await t.sendKeyEvent(key);
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    expect(t.takeException(), isNull);
  }

  testWidgets('Large window PDF preserves the page and draft on resize',
      (t) async {
    final c = await open(t);
    try {
      final page = t.element(viewer);
      await select(t, c, 0);
      expect(t.getRect(viewer).overlaps(t.getRect(thought)), isFalse);
      final initial = c.viewSize;
      await t.enterText(field, 'keep my note');
      final draft = t.widget<TextField>(field).controller!;
      draft.selection = const TextSelection.collapsed(offset: 3);
      t.view.viewInsets = const FakeViewPadding(bottom: 360);
      await t.pump();
      expect(c.viewSize, initial);
      expect(t.getRect(field).bottom, lessThanOrEqualTo(540));
      t.view.resetViewInsets();
      t.view.physicalSize = const Size(680, 900);
      await t.pump();
      expect(t.getRect(viewer).overlaps(t.getRect(thought)), isTrue);
      expect(t.widget<TextField>(field).controller, same(draft));
      expect(draft.selection.extentOffset, 3);
      t.view.physicalSize = const Size(1440, 900);
      await t.pump();
      expect(c.viewSize, initial);
      expect(t.widget<TextField>(field).controller!.text, 'keep my note');
      await t.binding.handlePopRoute();
      await t.pump();
      expect(thought, findsNothing);
      expect(t.element(viewer), same(page));
      expect(c.pageNumber, 2);
      expect(t.takeException(), isNull);
    } finally {
      await closeReader(t);
    }
  }, variant: const TargetPlatformVariant({
    TargetPlatform.android,
    TargetPlatform.windows,
  }));

  testWidgets('Android short landscape PDF chat respects automatic and explicit split',
      (t) async {
    final c = await open(t, size: const Size(820, 390));
    try {
      final page = t.element(viewer);
      final before = t.getRect(viewer);
      Future<void> startChat() async {
        final bar = find.byType(PdfTopAppBar);
        if (bar.evaluate().isEmpty) await key(t, LogicalKeyboardKey.enter);
        t.widget<PdfTopAppBar>(bar).onToggleAiChat();
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        expect(chat, findsOneWidget);
      }

      Prefs().aiChatDisplayMode = AiChatDisplayMode.adaptive;
      await startChat();
      expect(find.byType(ReaderPanel), findsOneWidget);
      expect(t.getRect(viewer), before);
      await t.binding.handlePopRoute();
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      Prefs().aiChatDisplayMode = AiChatDisplayMode.split;
      await startChat();
      expect(find.byType(ReaderPanel), findsNothing);
      expect(t.getSize(viewer).width, lessThan(before.width));
      expect(t.element(viewer), same(page));
      expect(c.pageNumber, 2);
      expect(t.takeException(), isNull);
    } finally {
      Prefs().aiChatDisplayMode = AiChatDisplayMode.adaptive;
      await closeReader(t);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Windows PDF keeps filters while adding and deleting a mark',
      (t) async {
    final c = await open(t);
    try {
      await key(t, LogicalKeyboardKey.enter);
      await tap(t, find.byIcon(EvaIcons.edit));
      final sort =
          find.descendant(of: notes, matching: find.byIcon(Icons.sort));
      await waitForPdf(t, () => sort.evaluate().isNotEmpty);
      final l = L10n.of(t.element(notes));
      await tap(t, sort);
      await tap(t, find.text(l.noteListShowBookmark));
      await key(t, LogicalKeyboardKey.escape);
      final hidden = find.byTooltip(l.notesBookmarksHidden);
      expect(hidden, findsOneWidget);
      final pane = t.element(notes);
      final entry = find.descendant(of: notes, matching: find.text('ALPHA'));
      expect(entry, findsNothing);

      await selectText(t, c, 0);
      Finder action(IconData icon) => find.descendant(
          of: find.byType(PdfContextMenuOverlay), matching: find.byIcon(icon));
      await tap(t, action(AntDesign.highlight_outline));
      await waitForPdf(t, () => entry.evaluate().isNotEmpty);
      expect(t.element(notes), same(pane));
      expect(hidden, findsOneWidget);
      await tap(t, action(Icons.delete_outline));
      await tap(t, action(EvaIcons.close_circle));
      await waitForPdf(t, () => entry.evaluate().isEmpty);
      expect(t.element(notes), same(pane));
      expect(hidden, findsOneWidget);
      expect(c.pageNumber, 2);
      expect(t.takeException(), isNull);
    } finally {
      await closeReader(t);
    }
  }, variant: desktop);

  testWidgets('Windows PDF Enter Escape PageDown needs no intervening click',
      (t) async {
    final c = await open(t);
    try {
      final top = find.byType(PdfTopAppBar);
      await key(t, LogicalKeyboardKey.enter);
      expect(top, findsOneWidget);
      await key(t, LogicalKeyboardKey.escape);
      expect(top, findsNothing);
      await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await t.pump();
      expect(c.pageNumber, 3);
      await t.sendKeyEvent(LogicalKeyboardKey.pageUp);
      await t.pump();
      expect(c.pageNumber, 2);
    } finally {
      await closeReader(t);
    }
  }, variant: desktop);

  for (final reduced in [true, false]) {
    testWidgets(
        'Windows PDF hidden AI history yields Escape (reduced=$reduced)',
        (t) async {
      final c = await open(t, reduced: reduced);
      try {
        await key(t, LogicalKeyboardKey.enter);
        t.widget<PdfTopAppBar>(find.byType(PdfTopAppBar)).onToggleAiChat();
        await waitForPdf(t, () => chat.evaluate().isNotEmpty);
        final chatEditor =
            find.descendant(of: chat, matching: find.byType(TextField));
        await waitForPdf(t, () => chatEditor.evaluate().isNotEmpty);
        final ai = t.state<AiChatStreamState>(chat);
        await t.enterText(chatEditor, 'keep AI input');
        await t.pump();
        final route = ModalRoute.of(t.element(viewer))!;
        Future<void> history() async {
          await tap(t, find.byIcon(Icons.forum_outlined));
          expect(route.willHandlePopInternally, isTrue);
        }

        Future<void> checkChat() async {
          await t.pump(const Duration(milliseconds: 350));
          expect(t.state<AiChatStreamState>(chat), same(ai));
          expect(ai.inputController.text, 'keep AI input');
          expect(route.willHandlePopInternally, isFalse);
        }

        await history();
        await tap(t, find.byKey(const ValueKey('reader-tab-notes')));
        expect(route.willHandlePopInternally, isFalse);
        expect(notes, findsOneWidget);
        await key(t, LogicalKeyboardKey.escape);
        expect(notes, findsNothing);
        expect(viewer, findsOneWidget);
        await key(t, LogicalKeyboardKey.enter);
        t.widget<PdfTopAppBar>(find.byType(PdfTopAppBar)).onToggleAiChat();
        await t.pump();
        await checkChat();
        await history();
        await tap(t, find.byKey(const ValueKey('reader-tool-close')));
        expect(chat, findsNothing);
        expect(route.willHandlePopInternally, isFalse);
        await key(t, LogicalKeyboardKey.enter);
        t.widget<PdfTopAppBar>(find.byType(PdfTopAppBar)).onToggleAiChat();
        await t.pump();
        await checkChat();
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await key(t, LogicalKeyboardKey.keyF);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await t.pump();
        expect(drawer, findsOneWidget);
        expect(chat, findsOneWidget);
        await history();
        // Keep the directory above the chat when the two stop fitting.
        await t.tapAt(t.getRect(drawer).topLeft + const Offset(4, 4));
        await t.pump();
        t.view.physicalSize = const Size(700, 500);
        await t.pump();
        await t.pump(const Duration(milliseconds: 350));
        expect(chat, findsNothing);
        expect(drawer, findsOneWidget);
        expect(route.willHandlePopInternally, isFalse);
        await key(t, LogicalKeyboardKey.escape);
        expect(drawer, findsNothing);
        await checkChat();
        await key(t, LogicalKeyboardKey.escape);
        expect(chat, findsNothing);
        expect(c.pageNumber, 2);
      } finally {
        await closeReader(t);
      }
    }, variant: desktop);
  }

  for (final bottomChat in [false, true]) {
    testWidgets(
        'Windows PDF inline annotation clears touch keyboard (bottom=$bottomChat)',
        (t) async {
      final c = await open(t);
      try {
        t.view.physicalSize = const Size(1440, 800);
        await t.pump();
        final chatEditor =
            find.descendant(of: chat, matching: find.byType(TextField));
        if (bottomChat) {
          Prefs().aiPanelPosition = AiPanelPositionEnum.bottom;
          await key(t, LogicalKeyboardKey.enter);
          t.widget<PdfTopAppBar>(find.byType(PdfTopAppBar)).onToggleAiChat();
          await waitForPdf(
              t,
              () =>
                  chatEditor.evaluate().isNotEmpty && c.viewSize.height < 600);
          // The dock must still follow the keyboard when its own input owns it.
          await t.enterText(chatEditor, 'keep in chat');
          await t.pump();
          t.view.viewInsets = const FakeViewPadding(bottom: 320);
          await t.pump();
          expect(t.getRect(chatEditor).bottom, lessThanOrEqualTo(480));
          t.view.resetViewInsets();
          await t.pump();
        }
        await t.pump(const Duration(milliseconds: 350));
        final area = t.getRect(viewer);
        final page = c.pages[1];
        final text = (await t
            .runAsync(() => page.loadStructuredText(ensureLoaded: true)))!;
        final fragment =
            text.fragments.singleWhere((f) => f.text.trim() == 'LOW');
        final rect = fragment.bounds
            .toRectInDocument(page: page, pageRect: c.layout.pageLayouts[1]);
        final point = t
            .renderObject<RenderBox>(viewer)
            .localToGlobal(c.documentToLocal(rect.center));
        expect(point.dy, greaterThan(area.height * .8));
        await t.longPressAt(point);
        final menu = find.byType(PdfContextMenuOverlay);
        await waitForPdf(t, () => menu.evaluate().isNotEmpty);
        final annotate = find.descendant(
            of: menu,
            matching: find.text(L10n.of(t.element(menu)).pdfWriteAnnotation));
        await t.ensureVisible(annotate);
        await t.pump();
        await t.tap(annotate);
        final inline =
            find.descendant(of: menu, matching: find.byType(TextField));
        await waitForPdf(t, () => inline.evaluate().isNotEmpty);
        await t.enterText(inline, 'touch annotation $bottomChat');
        await t.pump(const Duration(milliseconds: 350));
        final save = find.descendant(
            of: menu,
            matching: find.byIcon(EvaIcons.checkmark_circle_2_outline));
        final inset = bottomChat ? 470.0 : 320.0;
        t.view.viewInsets = FakeViewPadding(bottom: inset);
        await t.pump();
        await t.pump(const Duration(milliseconds: 350));
        expect(t.getRect(viewer), area);
        expect(MediaQuery.viewInsetsOf(t.element(menu)).bottom,
            closeTo(inset - (800 - area.bottom), 1));
        for (final item in [inline, save]) {
          expect(item, findsOneWidget);
          expect(item.hitTestable(), findsOneWidget);
          expect(t.getRect(item).bottom, lessThanOrEqualTo(800 - inset));
        }
        await t.tap(save);
        await waitForPdf(t, () => menu.evaluate().isEmpty);
        if (bottomChat) {
          expect(
              t.widget<TextField>(chatEditor).controller!.text, 'keep in chat');
        }
        expect(c.pageNumber, 2);
        expect(t.takeException(), isNull);
      } finally {
        t.view.resetViewInsets();
        await closeReader(t);
      }
    }, variant: desktop);
  }

  testWidgets(
      'Windows PDF docks a real selection, preserves the reply, and distinguishes repeated text',
      (t) async {
    final c = await open(t);
    try {
      final initial = c.viewSize;
      final anchor = await select(t, c, 0);
      expect(c.viewSize.width, lessThan(initial.width));
      expect(t.getRect(viewer).overlaps(t.getRect(thought)), isFalse);
      final docked = c.viewSize;
      await t.enterText(field, 'Post A');
      await t.pump();
      expect(c.viewSize, docked);
      await tap(t, find.byIcon(Icons.arrow_upward_rounded));
      await waitForPdf(
          t,
          () =>
              find.text('Post A', findRichText: true).evaluate().isNotEmpty &&
              t.widget<TextField>(field).controller!.text.isEmpty);
      final rows = (await t.runAsync(() => bookNoteDao.selectBookNotesByBookId(
          fixture.book.id,
          includeThoughts: true,
          anchors: {anchor})))!;
      final post = rows.single;
      expect(post.isThought, isTrue);
      expect(post.readerNote, 'Post A');
      expect(post.content, 'ALPHA');
      expect(post.cfi, anchor);
      await tap(t, find.byKey(ValueKey('thought-reply-${post.thoughtId}')));
      await t.enterText(field, 'Reply draft');
      await key(t, LogicalKeyboardKey.arrowRight);
      await key(t, LogicalKeyboardKey.space);
      expect(c.pageNumber, 2);
      final state = t.state(thought);
      await tap(t, find.byKey(const ValueKey('reader-tab-notes')));
      expect(notes, findsOneWidget);
      expect(thought, findsNothing);
      await tap(t, find.byKey(const ValueKey('reader-tab-thoughts')));
      expect(t.state(thought), same(state));
      expect(t.widget<TextField>(field).controller!.text, 'Reply draft');
      await tap(t, find.byIcon(Icons.arrow_upward_rounded));
      await waitForPdf(
          t, () => t.widget<TextField>(field).controller!.text.isEmpty);
      final posts = (await t.runAsync(() => bookNoteDao.selectBookNotesByBookId(
          fixture.book.id,
          includeThoughts: true,
          anchors: {anchor})))!;
      expect(posts, hasLength(2));
      expect(posts.first.replyTo, post.thoughtId);
      final sync = (await t.runAsync(() async =>
          SqliteSnapshotCodec.extractRawSnapshot(await DBHelper().database)))!;
      final encoded = RawSqliteSnapshot.fromJson(sync.toJson())
          .notes
          .values
          .where((entry) => entry.cfi == anchor);
      expect(encoded.map((entry) => entry.type),
          unorderedEquals(posts.map((note) => note.type)));
      expect(encoded.map((entry) => entry.noteKey).toSet(), hasLength(2));
      final next = await select(t, c, 1);
      expect(next, isNot(anchor));
      expect(find.text('Post A', findRichText: true), findsNothing);
      expect(await select(t, c, 0), anchor);
      expect(find.text('Post A', findRichText: true), findsOneWidget);
      expect(c.pageNumber, 2);
    } finally {
      await closeReader(t);
    }
  }, variant: desktop);

  testWidgets(
      'Windows PDF rectangle keeps its annotation and an independent discussion',
      (t) async {
    final c = await open(t);
    try {
      final page = c.layout.pageLayouts[1];
      final doc = Rect.fromLTWH(page.left + .58 * page.width,
          page.top + .42 * page.height, .18 * page.width, .12 * page.height);
      final box = t.renderObject<RenderBox>(viewer);
      final original = Rect.fromPoints(
          box.localToGlobal(c.documentToLocal(doc.topLeft)),
          box.localToGlobal(c.documentToLocal(doc.bottomRight)));
      await key(t, LogicalKeyboardKey.enter);
      t.widget<PdfTopAppBar>(find.byType(PdfTopAppBar)).onStartRegionCapture();
      await t.pump();
      final overlay = find.byType(PdfRegionCaptureOverlay);
      final capture = t.widget<PdfRegionCaptureOverlay>(overlay);
      final region =
          capture.resolveRegionAnchor!(original.shift(-t.getTopLeft(overlay)))!;
      expect(region.pageNumber, 2);
      await t.runAsync(() => capture.onSaveRegionNote!(
          content: 'A diagram',
          readerNote: 'Handwritten note',
          pageNumber: 2,
          color: 'ff8800',
          regionAnchor: region));
      capture.onClose();
      await t.pump();
      final menu = find.byType(PdfContextMenuOverlay);
      await t.tapAt(original.center);
      await waitForPdf(t, () => menu.evaluate().isNotEmpty);
      final selection = t.widget<PdfContextMenuOverlay>(menu);
      expect(PdfLocator.decodeRegionAnchor(selection.anchorCfi), region);
      expect(selection.existingNoteId, isNotNull);
      await tap(
          t,
          find.descendant(
              of: menu,
              matching: find.text(L10n.of(t.element(menu)).thoughtWrite)));
      expect(t.widget<ThoughtSheet>(thought).quote.cfi, selection.anchorCfi);
      await t.enterText(field, 'My comment');
      await t.pump();
      await tap(t, find.byIcon(Icons.arrow_upward_rounded));
      await waitForPdf(
          t, () => t.widget<TextField>(field).controller!.text.isEmpty);
      final entries = (await t.runAsync(() => bookNoteDao
          .selectBookNotesByBookId(fixture.book.id,
              includeThoughts: true, anchors: {selection.anchorCfi})))!;
      expect(entries.singleWhere((entry) => !entry.isThought).readerNote,
          'Handwritten note');
      expect(entries.singleWhere((entry) => entry.isThought).readerNote,
          'My comment');
      expect(c.pageNumber, 2);
    } finally {
      await closeReader(t);
    }
  }, variant: desktop);

  testWidgets(
      'Windows PDF sidebars preserve the page across resize, zoom, tabs and Escape',
      (t) async {
    final c = await open(t);
    try {
      final book = c.viewSize;
      await key(t, LogicalKeyboardKey.enter);
      final top = find.byType(PdfTopAppBar);
      t.widget<PdfTopAppBar>(top).onToggleAiChat();
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      expect(chat, findsOneWidget);
      await waitForPdf(
          t,
          () => find
              .descendant(of: chat, matching: find.byType(TextField))
              .evaluate()
              .isNotEmpty);
      final aiState = t.state<AiChatStreamState>(chat);
      expect(t.getRect(viewer).overlaps(t.getRect(chat)), isFalse);
      await t.enterText(
          find.descendant(of: chat, matching: find.byType(TextField)),
          'AI draft');
      await t.pump();
      final before = c.viewSize;
      final drag = await t.startGesture(t.getCenter(split));
      await drag.moveBy(const Offset(-45, 0));
      await t.pump();
      await drag.moveBy(const Offset(-55, 0));
      await t.pump();
      expect(c.viewSize, before);
      await drag.up();
      await t.pump();
      expect(c.viewSize.width, lessThan(before.width));
      final after = c.viewSize;
      await tap(t, find.byKey(const ValueKey('reader-tab-notes')));
      expect(t.getRect(viewer).overlaps(t.getRect(notes)), isFalse);
      final notesElement = t.element(notes);
      t.view.physicalSize = const Size(640, 310);
      await t.pump();
      expect(c.viewSize.width, 640);
      expect(t.takeException(), isNull);
      t.view.physicalSize = const Size(1440, 900);
      await t.pump();
      expect(t.element(notes), same(notesElement));
      await tap(t, find.byKey(const ValueKey('reader-tab-chat')));
      expect(t.state<AiChatStreamState>(chat), same(aiState));
      expect(aiState.inputController.text, 'AI draft');
      expect(c.viewSize, after);
      await tap(t, find.byIcon(Icons.forum_outlined));
      expect(ModalRoute.of(t.element(viewer))!.willHandlePopInternally, isTrue);
      await key(t, LogicalKeyboardKey.escape);
      expect(
          ModalRoute.of(t.element(viewer))!.willHandlePopInternally, isFalse);
      expect(chat, findsOneWidget);
      expect(aiState.inputController.text, 'AI draft');
      await tap(t, find.byIcon(Icons.arrow_downward));
      expect(c.viewSize.width, book.width);
      expect(c.viewSize.height, lessThan(book.height));
      await tap(t, find.byIcon(Icons.arrow_forward));
      expect(c.viewSize, after);
      await tap(t, find.byKey(const ValueKey('reader-tab-notes')));
      expect(t.element(notes), same(notesElement));
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await key(t, LogicalKeyboardKey.keyF);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pump();
      expect(drawer, findsOneWidget);
      expect(t.getRect(viewer).overlaps(t.getRect(drawer)), isFalse);
      expect(t.getRect(viewer).overlaps(t.getRect(notes)), isFalse);
      expect(c.pageNumber, 2);
      t.view.physicalSize = const Size(720, 600);
      await t.pump();
      expect(viewer, findsOneWidget);
      expect(drawer, findsOneWidget);
      expect(notes, findsNothing);
      expect(c.viewSize.width, 720);
      await key(t, LogicalKeyboardKey.escape);
      expect(drawer, findsNothing);
      expect(t.element(notes), same(notesElement));
      await key(t, LogicalKeyboardKey.escape);
      expect(notes, findsNothing);
      expect(viewer, findsOneWidget);
      t.view.physicalSize = const Size(1440, 900);
      await t.pump();
      await c.setZoom(c.centerPosition, c.currentZoom * 1.8,
          duration: Duration.zero);
      await key(t, LogicalKeyboardKey.enter);
      t.widget<PdfTopAppBar>(top).onToggleAiChat();
      await t.pump();
      expect(c.viewSize, book);
      expect(c.pageNumber, 2);
      expect(aiState.inputController.text, 'AI draft');
    } finally {
      await closeReader(t);
    }
  }, variant: desktop);
}
