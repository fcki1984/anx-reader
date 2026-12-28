import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/providers/reading_completion_provider.dart';
import 'package:anx_reader/widgets/reading_page/side_by_side.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart'
    show PageTurn;
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/page/home_page/notes_page.dart';
import 'package:anx_reader/page/search/library_results.dart';
import 'package:anx_reader/service/book_index/library_search.dart';
import 'package:anx_reader/widgets/ai/book_lookup.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reading_page.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/topic_record.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart' as provider;

Future<Book> _epub({bool longChapter = false, bool drawer = false}) async {
  final (title, name) = switch ((drawer, longChapter)) {
    (true, _) => ('Directory fixture', 'drawer'),
    (_, true) => ('Paging fixture', 'paging'),
    _ => ('Footnote and resume', 'citation'),
  };
  final book = Book.mock().copyWith(
      id: -1,
      title: title,
      lastReadPosition: '',
      readingPercentage: longChapter ? .979 : 0,
      filePath: 'file/ci-$name.epub');
  final zip = Archive();
  for (final entry in {
    'mimetype': 'application/epub+zip',
    'META-INF/container.xml':
        '<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>',
    'book.opf':
        '<package xmlns="http://www.idpf.org/2007/opf"><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>',
    'a.xhtml': longChapter
        ? '<html xmlns="http://www.w3.org/1999/xhtml"><body>'
            '${List.generate(120, (i) => "<p>The letter was sealed. These paragraphs span many pages. Paragraph $i.</p>").join()}'
            '</body></html>'
        : '<html xmlns="http://www.w3.org/1999/xhtml"><body><p>The letter was sealed. <a role="doc-noteref" href="b.xhtml#note">[1]</a></p></body></html>',
    'b.xhtml':
        '<html xmlns="http://www.w3.org/1999/xhtml"><body><p id="note">The letter was opened at midnight.</p></body></html>',
  }.entries) {
    zip.addFile(ArchiveFile.string(entry.key, entry.value));
  }
  await File(book.fileFullPath).writeAsBytes(ZipEncoder().encode(zip));
  book.id = await bookDao.insertBook(book);
  return book;
}

// After each test, TestWidgetsFlutterBinding clears lifecycleState.
// WidgetsApp then ignores navigation notifications until Android reports an
// attached app. Resume the actual activity before mounting the test shelf;
// never register Back ourselves or synthesize the gesture under test.
Future<void> _foregroundForBack(WidgetTester t) async {
  if (t.binding.lifecycleState != AppLifecycleState.resumed) {
    debugPrint('ANX_READER_HOME initial=${t.binding.lifecycleState}');
    for (final state in [AppLifecycleState.paused, AppLifecycleState.resumed]) {
      final deadline = Stopwatch()..start();
      while (t.binding.lifecycleState != state &&
          deadline.elapsed < const Duration(seconds: 20)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(t.binding.lifecycleState, state);
    }
  }
  debugPrint('Android reader: Back lifecycle=${t.binding.lifecycleState}');
}

Future<void> _checkBars(String stage, {required bool status}) async {
  const channel = MethodChannel('com.anxcye.anx_reader/reader_bars');
  final bars = await channel.invokeMapMethod<String, bool>('visibleBars');
  debugPrint('Android reader: $stage system bars=$bars');
  expect(bars, {'status': status, 'navigation': true}, reason: stage);
}

// Record Android's navigation notification without handling it. A system
// overlay can otherwise consume Back before the activity sees it.
class _BackProbe with WidgetsBindingObserver {
  int gestures = 0;
  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    if (!backEvent.isButtonEvent) gestures++;
    debugPrint('Android reader: system back #$gestures started, '
        'edge=${backEvent.swipeEdge} button=${backEvent.isButtonEvent}');
    // Never claim or complete Back on behalf of the production page.
    return false;
  }

  @override
  Future<bool> didPopRoute() async {
    debugPrint('Android reader received platform Back');
    return false;
  }
}

// Keep the full reader and Android WebView mounted. Without this, a Flutter
// route stack can pass while a return swipe still advances the EPUB.
void registerReaderDrawerTest() {
  testWidgets('Android drawer back keeps chapter, CFI and first visible text',
      (t) async {
    final server = Server();
    await server.start(portOverride: 0);
    final oldStyle = Prefs().pageTurnStyle;
    final propagate = t.binding.shouldPropagateDevicePointerEvents;
    t.binding.shouldPropagateDevicePointerEvents = true;
    addTearDown(() async {
      t.binding.shouldPropagateDevicePointerEvents = propagate;
      Prefs().pageTurnStyle = oldStyle;
      await server.stop();
      debugPrint('ANX_DIRECTORY_DONE');
    });
    debugPrint('ANX_DIRECTORY_BEGIN');
    await t.pump(const Duration(seconds: 2));
    await _foregroundForBack(t);
    Prefs().pageTurnStyle = PageTurn.noAnimation;
    final probe = _BackProbe();
    t.binding.addObserver(probe);
    addTearDown(() => t.binding.removeObserver(probe));
    final book = await _epub(longChapter: true, drawer: true);
    final shelf = await _mount(t);
    await shelf.open(book);
    final reader = epubPlayerKey.currentState!;
    final page = readingPageKey.currentState!;
    final web = reader.webViewController;
    await shelf.wait('long chapter',
        () => reader.chapterCurrentPage == 1 && reader.chapterTotalPages >= 4);
    reader.nextPage();
    await shelf.wait('second page', () => reader.chapterCurrentPage == 2);
    await t.pump(const Duration(milliseconds: 350));
    final origin = reader.cfi;
    // Include the paragraph number. Consecutive paragraphs share the
    // opening phrase, so 60 characters can be identical on different pages.
    Future<dynamic> firstLine() => web.evaluate(
        "reader.view.lastLocation.range.toString().trim().slice(0, 120)");
    final first = await firstLine();
    expect(origin, startsWith('epubcfi(/6/2'));
    expect(first, isA<String>().having((v) => v.trim(), 'visible', isNotEmpty));
    final width = t.view.physicalSize.width;
    final left = (width * .008).round().clamp(3, 18);
    final y = (t.view.physicalSize.height * .51).round();
    final right = (width * .52).round();

    Future<void> check(String stage, {required bool open}) async {
      expect(reader.mounted, isTrue, reason: stage);
      expect(page.directoryOpen, open, reason: stage);
      expect(await web.evaluate('reader.view.renderer.inert'), open,
          reason: stage);
      expect(reader.chapterCurrentPage, 2, reason: stage);
      expect(reader.cfi, origin, reason: stage);
      expect(await firstLine(), first, reason: stage);
      await _checkBars(stage, status: false);
      debugPrint('Android reader: drawer $stage unchanged, open=$open');
    }

    for (final stage in ['fast', 'slow', 'cancel']) {
      await page.tocHandler();
      await shelf.wait(
          '$stage directory open',
          () =>
              page.directoryOpen && find.byType(Drawer).evaluate().isNotEmpty);
      await t.pump(const Duration(milliseconds: 450));
      await check('before $stage', open: true);
      final x = stage == 'cancel' ? (width * .065).round() : right;
      final before = probe.gestures;
      debugPrint('Android reader: stage=$stage nav=${t.view.viewPadding.bottom} '
          'insets=${t.view.viewInsets.bottom} '
          'history=${ModalRoute.of(page.context)?.willHandlePopInternally}');
      debugPrint('ANX_BACK_SWIPE $left $y $x $y $stage');
      if (stage == 'cancel') {
        // An unrecognized edge touch is not a cancelled system gesture.
        await shelf.wait('Android began the cancellable edge gesture',
            () => probe.gestures > before);
        await t.pump(const Duration(milliseconds: 1900));
        await check('cancel', open: true);
        final logical = t.view.physicalSize / t.view.devicePixelRatio;
        await t.tapAt(Offset(logical.width * .94, logical.height * .54));
      }
      await shelf.wait('$stage directory closed', () => !page.directoryOpen);
      expect(probe.gestures, before + 1, reason: 'One system gesture: $stage');
      await t.pump(const Duration(milliseconds: 440));
      await check(stage == 'cancel' ? 'scrim' : stage, open: false);
    }

    // Only the next independent touch should turn a page.
    final start = (width * .84).round();
    final finish = (width * .14).round();
    debugPrint('ANX_READER_SWIPE $start $y $finish $y');
    await shelf.wait(
        'independent forward turn', () => reader.chapterCurrentPage == 3);
    await t.pump(const Duration(milliseconds: 400));
    expect(reader.chapterCurrentPage, 3);
    expect(reader.cfi, isNot(origin));
    expect(await firstLine(), isNot(first));

    // The same real WebView now receives a cancelled edge swipe and a
    // committed one, with no tool or local history entry above the page.
    final position = reader.cfi;
    final line = await firstLine();
    final route = ModalRoute.of(page.context)!;
    final nav = route.navigator!;
    expect(route.popGestureEnabled, isTrue);
    final count = probe.gestures;
    var moved = false;
    void sample() {
      if (nav.userGestureInProgress && route.animation!.value < 1) moved = true;
    }
    route.animation!.addListener(sample);
    await _checkBars('before reader cancel', status: false);
    debugPrint('ANX_BACK_SWIPE $left $y ${(width * .065).round()} $y bookcancel');
    await shelf.wait('cancelled reader gesture', () =>
        moved && !nav.userGestureInProgress && route.animation!.isCompleted);
    route.animation!.removeListener(sample);
    expect(probe.gestures, count + 1);
    expect(page.directoryOpen, isFalse);
    expect(reader.cfi, position);
    expect(await firstLine(), line);
    expect(reader.chapterCurrentPage, 3);
    await _checkBars('after reader cancel', status: false);
    debugPrint('ANX_BACK_SWIPE $left $y $right $y bookexit');
    await shelf.wait('reader really returned to its shelf', () =>
        !reader.mounted && find.text('Test shelf').evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 500));
    expect(probe.gestures, count + 2);
    expect(nav.userGestureInProgress, isFalse);
    await _checkBars('after reader exit', status: true);
    debugPrint('Android reader: PASS full screen cancel and exit to shelf');
    await t.pumpWidget(const SizedBox.shrink());
    debugPrint(
        'Android reader: PASS fast, slow, cancel, scrim and next independent turn');
  });
}

// The audio test initializes the app's audio service before these cases.
void registerReaderResumeTest(Book Function() pdfBook) {
  late Book epub;
  late Book pdf;

  Future<bool> secondChapter() async {
    final state = epubPlayerKey.currentState;
    return state != null &&
        state.ready &&
        state.cfi.startsWith('epubcfi(/6/4') &&
        await state.webViewController.evaluate(
                'reader.view.renderer.getContents()[0]?.index === 1') ==
            true;
  }

  group('Android reader', () {
    setUpAll(() async {
      final server = Server();
      await server.start(portOverride: 0);

      epub = await _epub();
      pdf = (await bookDao.selectBookById(pdfBook().id)).copyWith(
          lastReadPosition: PdfLocator.encodePageCfi(1), readingPercentage: 0);
      await bookDao.updateBook(pdf);
    });
    tearDownAll(() => Server().stop());

    testWidgets('cross-book citation, explicit resume and reopen', (t) async {
      final ui = await _mount(t);
      final shelf = ui.ref;
      final open = ui.open;
      final close = ui.close;
      final wait = ui.wait;
      Future<void> tapText(String label) async {
        await wait(label, () => find.text(label).evaluate().isNotEmpty);
        final button = find.text(label).first;
        await t.pump(const Duration(milliseconds: 500));
        await t.ensureVisible(button);
        await wait(label, () => button.hitTestable().evaluate().isNotEmpty);
        await t.tap(button);
        await t.pump(const Duration(milliseconds: 500));
      }

      Future<void> cite(Book book, String needle,
          {bool chapter = false}) async {
        final matches = await BookIndex.instance.search(book, needle);
        final passage = matches.firstWhere((p) => p.text.contains(needle));
        final citation = BookCitation.match(1, passage, needle, source: (
          title: book.title,
          fingerprint: await topicFingerprint(book)
        ));
        final before = (await bookDao.selectBookById(book.id)).lastReadPosition;
        unawaited(showModalBottomSheet<void>(
            context: navigatorKey.currentContext!,
            builder: (_) =>
                SafeArea(child: TopicCitationButton(citation: citation))));
        await wait(
            'citation button',
            () => find
                .byType(TopicCitationButton)
                .hitTestable()
                .evaluate()
                .isNotEmpty);
        await t.pump(const Duration(milliseconds: 600));
        await t.tap(find.byType(TopicCitationButton));
        if (chapter) {
          await tapText('View chapter');
          await wait('chapter sheet',
              () => find.byType(SourceChapter).evaluate().isNotEmpty);
        }
        await wait('citation preview',
            () => find.text('Continue reading here').evaluate().isNotEmpty);
        expect(
            (await bookDao.selectBookById(book.id)).lastReadPosition, before);
        await tapText('Continue reading here');
      }

      await open(epub);
      final reader = epubPlayerKey.currentState!;
      await wait('first EPUB section', () => reader.cfi.isNotEmpty);
      final original = reader.cfi;
      await cite(pdf, 'LEFT_COL_SECOND_LINE');
      Future<bool> pageTwoSaved() async =>
          PdfLocator.extractPageNumber(
              (await bookDao.selectBookById(pdf.id)).lastReadPosition) ==
          2;
      await wait('native PDF saved at citation', pageTwoSaved);
      expect(
          (await bookDao.selectBookById(epub.id)).lastReadPosition, original);
      await close();
      await open(pdf);
      expect(shelf.read(currentReadingProvider).chapterCurrentPage, 2);
      debugPrint(
          'Android reader: PASS EPUB to PDF citation and reopen at page 2');

      await cite(epub, 'midnight', chapter: true);
      await wait('EPUB second chapter', secondChapter);
      await wait('EPUB saved at citation', () async {
        final saved = (await bookDao.selectBookById(epub.id)).lastReadPosition;
        return saved.startsWith('epubcfi(/6/4') && saved != original;
      });
      await close();
      expect((await bookDao.selectBookById(epub.id)).lastReadPosition,
          isNot(original));
      expect(await pageTwoSaved(), isTrue);
      await open(epub);
      await wait('reopen second chapter', secondChapter);
      await close();
      debugPrint(
          'Android reader: PASS PDF to EPUB chapter preview, resume and reopen');

      await t.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('temporary notes and library hits resume only on request',
        (t) async {
      final reader = await _mount(t);
      final shelf = reader.ref;
      final open = reader.open;
      final close = reader.close;
      final wait = reader.wait;
      // Notes open temporarily. Library hits first preview, then explicitly
      // resume on the second chapter / page 2. A second confirmation in
      // in-book search moves the saved position back to the first page.
      Future<void> checkTemporary(Book book, {required bool notes}) async {
        final source = book.isPdf ? 'LEFT_COL_SECOND_LINE' : 'midnight';
        final target = book.isPdf ? 'E2E_SEARCH_TOKEN' : 'sealed';
        final job = LibrarySearch(source);
        await job.run(() {});
        final hit =
            job.results.singleWhere((r) => r.book.id == book.id).shown.first;
        Future<String> position() async =>
            (await bookDao.selectBookById(book.id)).lastReadPosition;
        var before = await position();
        final note = notes
            ? await bookNoteDao.addThought(
                bookId: book.id,
                cfi: hit.passage.locator,
                content: hit.passage.text,
                chapter: hit.passage.chapter,
                text: 'Check the first page')
            : null;
        unawaited(navigatorKey.currentState!.push<void>(MaterialPageRoute(
          builder: (_) => Scaffold(
              body: notes
                  ? const NotesPage()
                  : LibraryResults(
                      job: job,
                      semantic: false,
                      onSemantic: (_) {},
                      onSubmit: null,
                      onStop: () {})),
        )));
        final entries = notes
            ? find.byTooltip('Open passage')
            : find.textContaining(source, findRichText: true);
        await wait('temporary source', () => entries.evaluate().isNotEmpty);
        await t.pump(const Duration(milliseconds: 600));
        final entry = entries.first;
        await t.ensureVisible(entry);
        await t.tap(entry);
        final resume = find.text('Continue reading here');
        if (!notes) {
          await wait('library preview', () => resume.evaluate().isNotEmpty);
          await t.pump(const Duration(milliseconds: 500));
          expect(await position(), before);
          expect(find.byType(PdfReadingPage), findsNothing);
          expect(epubPlayerKey.currentState, isNull);
          await navigatorKey.currentState!.maybePop();
          await t.pump(const Duration(milliseconds: 600));
          expect(await position(), before);
          await wait('library entry after cancel',
              () => entry.hitTestable().evaluate().isNotEmpty);
          await t.tap(entry);
          await wait('reopen preview', () => resume.evaluate().isNotEmpty);
          await t.pump(const Duration(milliseconds: 500));
          await t.ensureVisible(resume);
          await t.tap(resume);
          await wait('saved library hit', () async {
            final saved = await position();
            return book.isPdf
                ? PdfLocator.extractPageNumber(saved) == 2
                : saved.startsWith('epubcfi(/6/4');
          });
          before = await position();
        }
        if (book.isPdf) {
          await wait(
              'temporary page 2',
              () =>
                  find.byType(PdfReadingPage).evaluate().isNotEmpty &&
                  find
                      .byKey(const ValueKey('reader-opening-paper'))
                      .evaluate()
                      .isEmpty &&
                  shelf.read(currentReadingProvider).chapterCurrentPage == 2);
          await t.pump(const Duration(milliseconds: 500));
          await t.tapAt(t.getCenter(find.byType(PdfReadingPage)));
          final search = find.byTooltip('Find in book');
          await wait(
              'PDF search', () => search.hitTestable().evaluate().isNotEmpty);
          await t.pump(const Duration(milliseconds: 500));
          await t.tap(search);
        } else {
          await wait('temporary second chapter', secondChapter);
          unawaited(readingPageKey.currentState!.findInBook());
        }
        final lookup = find.byType(BookLookup);
        await wait('in-book search', () => lookup.evaluate().isNotEmpty);
        await t.pump(const Duration(milliseconds: 600));
        final field =
            find.descendant(of: lookup, matching: find.byType(TextField));
        t.widget<TextField>(field).controller!.text = target;
        final submit =
            find.descendant(of: lookup, matching: find.byIcon(Icons.search));
        await t.tap(submit);
        final match =
            find.descendant(of: lookup, matching: find.byType(ListTile));
        await wait('in-book match', () => match.evaluate().isNotEmpty);
        await t.ensureVisible(match.first);
        await t.tap(match.first);
        await wait('in-book preview', () => resume.evaluate().isNotEmpty);
        expect(
            (await bookDao.selectBookById(book.id)).lastReadPosition, before);
        await t.pump(const Duration(milliseconds: 500));
        await t.ensureVisible(resume);
        await t.tap(resume);
        // Do not wait for a save timer. Close as soon as the target is visible.
        Future<bool> firstPage() async {
          if (book.isPdf) {
            return shelf.read(currentReadingProvider).chapterCurrentPage == 1;
          }
          final state = epubPlayerKey.currentState;
          return state != null &&
              state.ready &&
              state.cfi.startsWith('epubcfi(/6/2') &&
              await state.webViewController.evaluate(
                      'reader.view.renderer.getContents()[0]?.index === 0') ==
                  true;
        }

        await wait('first page visible', firstPage);
        await close(temporary: true);
        await wait('new saved position', () async {
          final saved =
              (await bookDao.selectBookById(book.id)).lastReadPosition;
          return saved != before &&
              (book.isPdf
                  ? PdfLocator.extractPageNumber(saved) == 1
                  : saved.startsWith('epubcfi(/6/2'));
        });
        await open(book);
        await wait('reopen on first page', firstPage);
        await close();
        if (note != null) await bookNoteDao.changeThought(note, null);
        debugPrint(
            'Android reader: PASS ${notes ? "notes" : "library search"} to ${book.isPdf ? "PDF" : "EPUB"} search and immediate reopen');
      }

      for (final book in [pdf, epub]) {
        final saved = (await bookDao.selectBookById(book.id)).copyWith(
            lastReadPosition: book.isPdf
                ? PdfLocator.encodePageCfi(2)
                : 'epubcfi(/6/4!/2/2,/1:0,/1:34)');
        for (final notes in [true, false]) {
          await bookDao.updateBook(notes
              ? saved
              : saved.copyWith(lastReadPosition: '', readingPercentage: 0));
          await checkTemporary(book, notes: notes);
        }
      }
      await t.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('EPUB page input and completion after parallel reading',
        (t) async {
      final oldStyle = Prefs().pageTurnStyle;
      final oldShortcut = Prefs().keyboardShortcutTurnPage;
      addTearDown(() {
        Prefs().pageTurnStyle = oldStyle;
        Prefs().keyboardShortcutTurnPage = oldShortcut;
      });
      Prefs().pageTurnStyle = PageTurn.noAnimation;
      Prefs().keyboardShortcutTurnPage = true;
      final primary = await _epub(longChapter: true);
      final shelf = await _mount(t);
      final listening =
          shelf.ref.listenManual(readingCompletionProvider, (_, __) {});
      Future<bool> listed() async =>
          (await shelf.ref.read(readingCompletionProvider.future))
              .any((b) => b.id == primary.id);
      expect(await listed(), isTrue);
      await shelf.open(primary);
      final reader = epubPlayerKey.currentState!;
      Future<void> page(int n) => shelf.wait(
          'page $n of the first chapter',
          () =>
              reader.chapterCurrentPage == n &&
              reader.chapterTotalPages >= 4 &&
              reader.cfi.startsWith('epubcfi(/6/2'));
      await page(1);
      reader.nextPage();
      await page(2);
      reader.pageInput
          .onSignal(const PointerScrollEvent(scrollDelta: Offset(0, 120)));
      await page(3);
      Future<void> shortcut(LogicalKeyboardKey key) async {
        readingPageKey.currentState!.requestReaderFocus();
        await t.pump();
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await t.sendKeyEvent(key);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      }

      await shortcut(LogicalKeyboardKey.bracketLeft);
      await page(2);
      await shortcut(LogicalKeyboardKey.bracketRight);
      await page(3);
      final other = await bookDao.selectBookById(epub.id);
      final saved = other.lastReadPosition;
      readingPageKey.currentState!
          .openNoteReference(other, 'epubcfi(/6/2!/2/2,/1:0,/1:22)');
      await shelf.wait(
          'second pane',
          () => t
              .stateList<EpubPlayerState>(find.byType(EpubPlayer))
              .any((p) => p.widget.reference && p.ready && p.cfi.isNotEmpty));
      t.widget<ReferenceToolbar>(find.byType(ReferenceToolbar)).onClose();
      await shelf.wait('close reference',
          () => find.byType(ReferenceToolbar).evaluate().isEmpty);
      await shelf.close();
      expect((await bookDao.selectBookById(primary.id)).readingPercentage,
          lessThan(.6));
      expect((await bookDao.selectBookById(epub.id)).lastReadPosition, saved);
      expect(await listed(), isFalse);
      listening.close();
      await t.pumpWidget(const SizedBox.shrink());
      debugPrint(
          'Android reader: PASS EPUB pages 2 3 2 3, parallel return and completion');
    });

    testWidgets('system Back closes just the footnote', (t) async {
      await _foregroundForBack(t);
      final probe = _BackProbe();
      t.binding.addObserver(probe);
      addTearDown(() => t.binding.removeObserver(probe));
      final shelf = await _mount(t);
      await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
      final wait = shelf.wait;
      final open = shelf.open;
      await bookDao.updateBook(
          epub.copyWith(lastReadPosition: '', readingPercentage: 0));
      await open(epub);
      final reader = epubPlayerKey.currentState!;
      final web = reader.webViewController;
      await wait('first EPUB section', () => reader.cfi.isNotEmpty);
      final original = reader.cfi;
      await web.execute('''
        window.__footnoteResizeErrors = 0;
        window.addEventListener("error", event => {
          if (event.message?.includes("ResizeObserver")) window.__footnoteResizeErrors++;
        });
      ''');
      await web.execute(
          'reader.view.renderer.getContents()[0].doc.querySelector("a").click()');
      await wait(
          'visible footnote',
          () async =>
              await web.evaluate(
                  'document.getElementById("footnote-dialog").style.display === "block"') ==
              true);
      await t.pump(const Duration(milliseconds: 400));
      final route = ModalRoute.of(reader.context)!;
      expect(route.isCurrent, isTrue);
      expect(reader.hasSelection, isFalse);
      await wait('Flutter registered the open footnote',
          () => route.popDisposition == RoutePopDisposition.doNotPop);
      expect(await reader.isFootNoteOpen(), isTrue);
      reader.pageInput
          .onSignal(const PointerScrollEvent(scrollDelta: Offset(0, 120)));
      await t.pump(const Duration(milliseconds: 400));
      expect(await reader.isFootNoteOpen(), isTrue);
      expect(reader.cfi, original);
      debugPrint('ANX_FOOTNOTE_BACK');
      await wait('Back dismisses only footnote', () async {
        if (!reader.mounted) fail('Back closed the reader');
        return !await reader.isFootNoteOpen() &&
            route.popDisposition == RoutePopDisposition.pop;
      });
      // Check several layout frames after the detached document has gone.
      await t.pump(const Duration(seconds: 2));
      expect(await web.evaluate('window.__footnoteResizeErrors'), 0);
      expect(await web.evaluate('window.footnoteSelection == null'), isTrue);
      expect(await reader.isFootNoteOpen(), isFalse);
      expect(reader.cfi, original);
      expect(epubPlayerKey.currentState, same(reader));
      debugPrint(
          'Android reader: PASS Back closes the footnote and keeps the EPUB position');

      await shelf.close();
      await t.pumpWidget(const SizedBox.shrink());
    });
  });
}

typedef _Shelf = ({
  WidgetRef ref,
  Future<void> Function(Book book) open,
  Future<void> Function({bool temporary}) close,
  Future<void> Function(String label, FutureOr<bool> Function() ready) wait,
});

Future<_Shelf> _mount(WidgetTester t) async {
  WidgetRef? mountedShelf;
  await t.pumpWidget(ProviderScope(
      child: provider.ChangeNotifierProvider<Prefs>.value(
          value: Prefs(),
          child: MaterialApp(
            navigatorKey: navigatorKey,
            navigatorObservers: [FlutterSmartDialog.observer],
            builder: FlutterSmartDialog.init(),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: Consumer(builder: (ctx, ref, _) {
              mountedShelf = ref;
              AnxToast.init(ctx);
              return const Scaffold(body: Text('Test shelf'));
            }),
          ))));
  Future<void> wait(String label, FutureOr<bool> Function() ready) async {
    for (var i = 0; i < 120; i++) {
      await t.pump(const Duration(milliseconds: 150));
      if (await ready()) return;
    }
    fail('Timed out waiting for $label');
  }

  // MaterialApp loads the deferred locale before mounting its home route.
  // A pumpWidget alone can return while the first frame is still empty.
  await wait(
      'mounted shelf',
      () =>
          mountedShelf != null &&
          find.text('Test shelf').evaluate().isNotEmpty);
  final shelf = mountedShelf!;

  Future<void> open(Book book) async {
    final current = await bookDao.selectBookById(book.id);
    unawaited(pushToReadingPage(shelf, shelf.context, current));
    await wait(
        'open ${book.title}',
        () => book.isPdf
            ? find.byType(PdfReadingPage).evaluate().isNotEmpty &&
                find
                    .byKey(const ValueKey('reader-opening-paper'))
                    .evaluate()
                    .isEmpty &&
                shelf.read(currentReadingProvider).chapterTotalPages == 3
            : epubPlayerKey.currentState?.ready == true);
  }

  Future<void> close({bool temporary = false}) async {
    final navigator = navigatorKey.currentState!;
    await navigator.maybePop();
    await wait(
        'close reader',
        () =>
            epubPlayerKey.currentState == null &&
            find.byType(PdfReadingPage).evaluate().isEmpty);
    if (temporary) await navigator.maybePop();
    await wait(
        'return to shelf', () => find.text('Test shelf').evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 400));
  }

  return (ref: shelf, open: open, close: close, wait: wait);
}
