import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_bottom_panels.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_drawer.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_sheet.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_overlays.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reading_page.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reflow_view.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_region_capture_overlay.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:anx_reader/widgets/reading_page/tts_fab.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:provider/provider.dart' as provider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';
import '../../integration_test/pdf_fixture.dart';

class _Wake extends WakelockPlusPlatformInterface {
  @override
  Future<void> toggle({required bool enable}) async {}
  @override
  Future<bool> get enabled async => false;
}

Future<void> _wait(WidgetTester t, bool Function() check) async {
  for (int i = 0; i < 140; ++i) {
    await t.pump(const Duration(milliseconds: 32));
    if (check()) return;
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 12)));
  }
  fail('PDF did not settle');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book book;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-pdf-motion');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    wakelockPlusPlatformInstance = _Wake();
    Pdfrx.cacheDirectoryPath = root.path;
    await pdfrxFlutterInitialize();
    await DBHelper().initDB();
    await L10n.delegate.load(const Locale('en'));
    book = Book.mock().copyWith(
        id: -1, filePath: 'file/motion.pdf', lastReadPosition: 'epubcfi(/6/2)');
    final file = File(book.fileFullPath);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(buildThreePageTestPdf());
    book.id = await bookDao.insertBook(book);
  });
  tearDownAll(() async {
    try {
      await PdfPersistenceCoordinator.instance.flushAll();
      await Sync().closeSyncV2StoreForTesting();
      await DBHelper.close();
      for (var attempt = 0; attempt < 30; attempt++) {
        try {
          if (root.existsSync()) {
            await root.delete(recursive: true);
          }
          break;
        } on PathAccessException {
          if (attempt == 29) rethrow;
          await PdfPersistenceCoordinator.instance.flushAll();
          await Sync().closeSyncV2StoreForTesting();
          await DBHelper.close();
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    } finally {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
    }
  });
  for (final (size, scale) in [
    (const Size(400, 800), 1.0),
    (const Size(800, 400), 1.0),
    (const Size(800, 360), 1.0),
    (const Size(800, 528), 1.0),
    (const Size(800, 360), 2.0),
    (const Size(360, 640), 2.0),
  ]) {
    testWidgets(
        'PDF scrub at $size, text $scale keeps the slider under the finger',
        (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final doc =
          (await t.runAsync(() => PdfDocument.openFile(book.fileFullPath)))!;
      addTearDown(() => t.runAsync(doc.dispose));
      int? target;
      await t.pumpWidget(MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                  padding: const EdgeInsets.only(bottom: 24),
                  textScaler: TextScaler.linear(scale)),
              child: child!),
          home: Scaffold(
              body: Align(
                  alignment: Alignment.bottomCenter,
                  child: SafeArea(
                      top: false,
                      child: ConstrainedBox(
                          constraints: BoxConstraints(
                              maxWidth: 600, maxHeight: size.height * .52),
                          child: PdfProgressPanel(
                              currentPage: 1,
                              totalPages: 3,
                              chapterTitle: 'Example',
                              isDocumentReady: true,
                              document: doc,
                              onGoToPage: (i) async {
                                target = i;
                              },
                              onPrevChapter: () {},
                              onNextChapter: () {},
                              onOpenThumbnails: () {})))))));
      await t.pumpAndSettle();
      final slider = find.byType(Slider);
      final initial = t.getCenter(slider);
      final finger = await t.startGesture(initial);
      await finger.moveBy(const Offset(35, 0));
      for (final ms in [0, 8, 16, 35]) {
        await t.pump(Duration(milliseconds: ms));
        expect(t.getCenter(slider), initial);
        expect(t.takeException(), isNull);
      }
      if (size.height >= 528 && scale == 1) {
        expect(find.byType(PdfPageView), findsOneWidget);
        await _wait(t, () => find.byType(RawImage).evaluate().isNotEmpty);
      }
      await finger.up();
      await t.pump();
      expect(t.getCenter(slider), initial);
      expect(target, greaterThan(1));
      await t.pumpWidget(const SizedBox());
    });
  }
  for (final ms in [8, 16]) {
    testWidgets(
        'PDF toolbar follows an interrupted show and reduced motion at ${ms}ms',
        (t) async {
      final shown = ValueNotifier(false);
      final reduced = ValueNotifier(false);
      const top = ValueKey('top');
      const bottom = ValueKey('bottom');
      await t.pumpWidget(MaterialApp(
          home: ListenableBuilder(
              listenable: Listenable.merge([shown, reduced]),
              builder: (context, _) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(disableAnimations: reduced.value),
                  child: PdfReaderChrome(
                      visible: shown.value,
                      onDismiss: () {},
                      top: const SizedBox(key: top, width: 400, height: 60),
                      bottom: const SizedBox(
                          key: bottom, width: 400, height: 60))))));
      double y(Key key) =>
          t.getTopLeft(find.byKey(key, skipOffstage: false)).dy;
      shown.value = true;
      await t.pump();
      await t.pump(const Duration(milliseconds: 48));
      final halfway = y(top);
      expect(halfway, inExclusiveRange(-60, 0));
      final below = y(bottom);
      shown.value = false;
      await t.pump();
      expect(y(top), closeTo(halfway, .01));
      await t.pump(Duration(milliseconds: ms));
      expect(y(top), lessThan(halfway));
      expect(y(bottom), greaterThan(below));
      await t.pump(const Duration(milliseconds: 39));
      shown.value = true;
      await t.pump();
      final before = y(top);
      await t.pump(Duration(milliseconds: ms));
      expect(y(top), greaterThan(before));
      reduced.value = true;
      await t.pump();
      expect(y(top), 0);
      shown.value = false;
      await t.pump();
      expect(find.byKey(top), findsNothing);
      reduced.value = false;
      await t.pumpAndSettle();
      shown.value = true;
      await t.pump();
      await t.pump(Duration(milliseconds: ms));
      expect(y(top), inExclusiveRange(-60, 0));
      await t.pumpAndSettle();
      await t.pumpWidget(const SizedBox());
      shown.dispose();
      reduced.dispose();
    });
  }
  testWidgets(
      'PDF only closes the top layer and keeps the rendered page and narration controls',
      (t) async {
    t.view.physicalSize = const Size(800, 500);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    t.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(paths, (_) async => root.path);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final reduced = ValueNotifier(false);
    await t.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: provider.ChangeNotifierProvider<Prefs>.value(
            value: Prefs(),
            child: MaterialApp(
              navigatorKey: navigatorKey,
              builder: (context, child) => ValueListenableBuilder<bool>(
                  valueListenable: reduced,
                  builder: (context, disabled, _) => MediaQuery(
                      data: MediaQuery.of(context)
                          .copyWith(disableAnimations: disabled),
                      child: child!)),
              localizationsDelegates: L10n.localizationsDelegates,
              home: const Scaffold(body: Text('shelf')),
            ))));
    await t.pumpAndSettle();
    Prefs().savePdfConfigForBook(
        book.id, const PdfConfig(viewMode: PdfViewMode.horizontalScroll));
    final paper = find.byKey(const ValueKey('reader-opening-paper'));
    // Back before the old document is painted, immediately followed by a
    // different book. A late render must never uncover the new reader.
    final previous = book.copyWith(id: -1, filePath: 'file/previous.pdf');
    await t.runAsync(() async {
      await File(previous.fileFullPath).writeAsBytes(buildThreePageTestPdf());
      previous.id = await bookDao.insertBook(previous);
    });
    final old = ReaderRoute<void>(
        cover: null,
        paper: Colors.white,
        builder: (_) => PdfReadingPage(
            book: previous, initialThemes: const [], cfi: 'epubcfi(/6/6)'));
    navigatorKey.currentState!.push(old);
    await t.pump();
    expect(paper, findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pump();
    expect(old.isCurrent, isFalse);
    final route = ReaderRoute<void>(
        cover: null,
        paper: Colors.white,
        builder: (_) => PdfReadingPage(book: book, initialThemes: const []));
    navigatorKey.currentState!.push(route);
    await t.pump();
    expect(paper, findsOneWidget);
    final viewer = find.byType(PdfViewer);
    PdfViewerController c() => t.widget<PdfViewer>(viewer).controller!;
    await _wait(
        t,
        () =>
            viewer.evaluate().isNotEmpty &&
            c().isReady &&
            c().visibleRenderState.value == PdfVisibleRenderState.ready);
    expect(c().pageNumber, 1);
    expect(
        t.widget<PdfReadingPage>(find.byType(PdfReadingPage)).book.id, book.id);
    final page = c().pageNumber;
    final original = c().viewSize;
    await t.pump(const Duration(milliseconds: 300));
    await t.pump();
    expect(paper, findsNothing);
    final top = find.byType(PdfTopAppBar);
    final fab = t.state(find.byType(TtsFab));
    Future<void> gesture(String method) async {
      final channel = SystemChannels.backGesture;
      final data = await t.binding.defaultBinaryMessenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall(method, {
            'touchOffset': [1.0, 200.0],
            'progress': 0.0,
            'swipeEdge': 0,
          })),
          null);
      if (method == 'startBackGesture') {
        expect(channel.codec.decodeEnvelope(data!), isFalse);
      }
      await t.pump(const Duration(milliseconds: 16));
    }

    Future<void> back({bool predictive = false}) async {
      if (predictive) {
        await gesture('startBackGesture');
        await gesture('cancelBackGesture');
        expect(route.popGestureEnabled, isFalse);
        await gesture('startBackGesture');
        await gesture('commitBackGesture');
      } else {
        await t.binding.handlePopRoute();
      }
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      expect(viewer, findsOneWidget);
      expect(c().pageNumber, page);
      expect(c().viewSize, original);
    }

    Future<void> chrome() async {
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(top, findsOneWidget);
    }

    expect(t.widget<PdfViewer>(viewer).params.paging!.duration,
        greaterThan(Duration.zero));
    reduced.value = true;
    await t.pump();
    expect(t.widget<PdfViewer>(viewer).params.paging!.duration, Duration.zero);
    await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await t.pump();
    expect(c().pageNumber, 2);
    await t.sendKeyEvent(LogicalKeyboardKey.pageUp);
    await t.pump();
    expect(c().pageNumber, 1);
    reduced.value = false;
    await t.pump();
    expect(t.widget<PdfViewer>(viewer).params.paging!.duration,
        greaterThan(Duration.zero));
    await chrome();
    await t.tap(find.byIcon(Icons.data_usage));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(find.byType(PdfProgressPanel), findsOneWidget);
    expect(route.popGestureEnabled, isFalse);
    await back(predictive: true);
    expect(find.byType(PdfProgressPanel), findsNothing);
    expect(top, findsOneWidget);
    await back();
    expect(top, findsNothing);
    expect(t.state(find.byType(TtsFab)), same(fab));
    await chrome();
    t.widget<PdfTopAppBar>(top).onStartRegionCapture();
    await t.pump();
    expect(find.byType(PdfRegionCaptureOverlay), findsOneWidget);
    await back(predictive: true);
    expect(find.byType(PdfRegionCaptureOverlay), findsNothing);
    await chrome();
    await t.tap(find.byIcon(Icons.color_lens));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    final style = t.widget<PdfStylePanel>(find.byType(PdfStylePanel));
    style.onConfigChanged(
        style.config.copyWith(marginCropMode: PdfMarginCropMode.auto));
    await t.pump();
    await _wait(t, () => c().currentZoom > c().minScale * 1.1);
    style.onOpenReflow();
    await t.pump();
    expect(find.byType(PdfReflowSheet), findsOneWidget);
    t.widget<PdfReflowSheet>(find.byType(PdfReflowSheet)).onCompareOriginal!();
    await back();
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    await t.pump();
    expect(find.byType(Dialog), findsNothing);
    expect(find.byType(PdfReflowSheet), findsNothing);
    await chrome();
    await t.tap(find.byIcon(Icons.toc));
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    expect(find.byType(PdfDrawer), findsOneWidget);
    await back(predictive: true);
    expect(find.byType(PdfDrawer), findsNothing);
    reduced.value = true;
    await t.pump();
    await chrome();
    await t.tap(find.byIcon(Icons.data_usage));
    await t.pump();
    expect(find.byType(PdfProgressPanel), findsOneWidget);
    expect(t.takeException(), isNull);
    await back();
    expect(find.byType(PdfProgressPanel), findsNothing);
    await t.tap(find.byIcon(Icons.toc));
    await t.pump();
    expect(find.byType(PdfDrawer), findsOneWidget);
    final search = t.widget<PdfDrawer>(find.byType(PdfDrawer));
    search.onStartSearch('E2E_SEARCH_TOKEN');
    await _wait(
        t,
        () =>
            t.widget<PdfDrawer>(find.byType(PdfDrawer)).searchStatus ==
            PdfSearchUiStatus.completedWithMatches);
    await back();
    expect(find.byType(PdfDrawer), findsNothing);
    reduced.value = false;
    await t.pump();
    await chrome();
    t.widget<PdfTopAppBar>(top).onRecognizeText!();
    await _wait(t, () => find.byType(PdfOcrSheet).evaluate().isNotEmpty);
    await back();
    expect(find.byType(PdfOcrSheet), findsNothing);
    c().textSelectionDelegate.selectAllText();
    await _wait(
        t,
        () =>
            c().textSelectionDelegate.hasSelectedText &&
            !route.popGestureEnabled);
    await back(predictive: true);
    expect(c().textSelectionDelegate.hasSelectedText, isFalse);
    await chrome();
    t.widget<PdfTopAppBar>(top).onToggleAiChat();
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    final divider = find.byKey(const ValueKey('pdf-split-divider'));
    expect(find.byType(AiChatStream), findsOneWidget);
    expect(t.getSize(divider).width, 24);
    final oldWidth = c().viewSize.width;
    await t.drag(divider, const Offset(-70, 0));
    await t.pump();
    expect(c().viewSize.width, lessThan(oldWidth));
    await _wait(
        t,
        () => find
            .descendant(
                of: find.byType(AiChatStream), matching: find.byType(Scaffold))
            .evaluate()
            .isNotEmpty);
    final chatScaffold = t.state<ScaffoldState>(find
        .descendant(
            of: find.byType(AiChatStream), matching: find.byType(Scaffold))
        .first);
    chatScaffold.openDrawer();
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    await t.binding.handlePopRoute();
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    expect(find.byType(AiChatStream), findsOneWidget);
    expect(chatScaffold.isDrawerOpen, isFalse);
    await back(predictive: true);
    expect(find.byType(AiChatStream), findsNothing);
    await c().goToPage(pageNumber: 2, duration: Duration.zero);
    await t.pump();
    await t.pump(const Duration(milliseconds: 48));
    final first = await t.startGesture(const Offset(370, 250));
    final second = await t.startGesture(const Offset(430, 250));
    for (var i = 0; i < 6; i++) {
      await first.moveBy(const Offset(-12, 0));
      await second.moveBy(const Offset(12, 0));
      await t.pump(const Duration(milliseconds: 16));
    }
    await t.pump(const Duration(milliseconds: 96));
    final manual = c().currentZoom;
    expect(manual, greaterThan(c().minScale * 1.1));
    await first.up();
    await second.up();
    await t.pump(const Duration(milliseconds: 400));
    for (int i = 0; i < 12; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await t.pump(const Duration(milliseconds: 32));
    }
    expect(c().currentZoom, closeTo(manual, .02));
    expect(route.popGestureEnabled, isTrue);
    await t.binding.handlePopRoute();
    await t.pump();
    await t.pump(const Duration(milliseconds: 450));
    expect(viewer, findsNothing);
    await t.pumpWidget(const SizedBox());
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump();
    }
    await t.runAsync(() => PdfPersistenceCoordinator.instance.flushAll());
    reduced.dispose();
  });
}
