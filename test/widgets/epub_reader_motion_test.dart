import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey, flushReadingBeforeWindowClose;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/page/book_player/image_viewer.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/webView/epub_webview.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:anx_reader/widgets/context_menu/context_menu.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/bookshelf/book_item.dart';
import 'package:anx_reader/widgets/reading_page/progress_widget.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:anx_reader/widgets/reading_page/side_by_side.dart';
import 'package:anx_reader/widgets/reading_page/toc_widget.dart';
import 'package:anx_reader/widgets/reading_page/tts_fab.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';
import 'package:webview_cef/webview_cef.dart' as cef;

class _Wake extends WakelockPlusPlatformInterface {
  final toggles = <bool>[];
  @override
  Future<void> toggle({required bool enable}) async => toggles.add(enable);
  @override
  Future<bool> get enabled async => toggles.lastOrNull ?? false;
}

class _Web extends Fake implements EpubWebViewController {
  final scripts = <String>[];
  final seeks = <Completer<EpubJavaScriptResult>>[];
  final handlers = <String, EpubJavaScriptHandler>{};

  @override
  Future<void> execute(String source) async => scripts.add(source);
  @override
  Future<void> setBrowserFocus(bool focus) async {}
  @override
  Future<bool> evaluate(String source) async {
    scripts.add(source);
    return source.contains('setReadingFocus(true');
  }
  @override
  Future<EpubJavaScriptResult> callAsyncJavaScript({required String functionBody}) {
    scripts.add(functionBody);
    final reply = Completer<EpubJavaScriptResult>();
    seeks.add(reply);
    return reply.future;
  }
  @override
  void addJavaScriptHandler({required String handlerName, required EpubJavaScriptHandler callback}) =>
      handlers[handlerName] = callback;

  void relocate(int id, double position) => handlers['onRelocated']!([
    <String, dynamic>{'seekId':id,'cfi':'cfi-$position','percentage':position,
      'chapterTotalPages':12,'chapterCurrentPage':4,'bookmark':{'exists':false}},
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late _Wake wake;
  late ValueNotifier<bool> reduced;
  late ReaderRoute<void> route;
  late _Web web;
  late Book book;
  setUp(() async {
    book = Book.mock().copyWith(filePath: 'file/sample.txt');
    SharedPreferences.setMockInitialValues({'autoTranslateSelection':false,'autoMarkSelection':false});
    await Prefs().initPrefs();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('reader-epub-motion-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    await Sync().takeProgressNoticeForBook(book);
    wake = _Wake();
    wakelockPlusPlatformInstance = wake;
    web = _Web();
    reduced = ValueNotifier(false);
  });

  tearDown(() async {
    await Sync().closeSyncV2StoreForTesting();
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive:true);
  });

  Future<void> mountShelf(WidgetTester t, {Widget child = const Text('shelf')}) async {
    t.view.physicalSize = const Size(800, 600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final manager = cef.WebviewManager();
    var next = 0;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(manager.pluginChannel,
      (call) async => call.method == 'create' ? [++next, next] : null);
    final initialized = manager.initialize();
    await t.pump();
    await t.pump(const Duration(milliseconds: 310));
    await initialized;
    await t.pumpWidget(ProviderScope(child: MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      builder: (context, child) => ValueListenableBuilder<bool>(
        valueListenable: reduced,
        builder: (context, disabled, _) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: disabled),
          child: child!,
        ),
      ),
      home: Scaffold(body: child),
    )));
    await t.pumpAndSettle();
  }

  Future<void> mount(WidgetTester t, {bool ready = true, String? initial = 'preview', bool resume = false}) async {
    await mountShelf(t);
    route = ReaderRoute<void>(cover: null, paper: Colors.white,
      builder: (_) => ReadingPage(key: readingPageKey, book: book, cfi: initial, resumeAtCfi: resume, initialThemes: const []));
    navigatorKey.currentState!.push(route);
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    final player = epubPlayerKey.currentState!;
    player.webViewController = web;
    await player.setHandler(web);
    expect(find.byKey(const ValueKey('reader-opening-paper')), findsOneWidget);
    if (!ready) return;
    await t.runAsync(() async {
      await web.handlers['onLoadEnd']!([]);
      await Sync().takeProgressNoticeForBook(book);
    });
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('reader-opening-paper')), findsNothing);
    expect(t.takeException(), isNull);
  }

  Future<void> startReading(WidgetTester t,
      {String last = 'remote',
      bool resume = false,
      String? initial,
      String? storedBeforeLoad,
      double firstPage = .39}) async {
    book = book.copyWith(
        filePath: 'file/sample.epub',
        lastReadPosition: last,
        readingPercentage: last.isEmpty ? 0 : .42);
    await t.runAsync(() async {
      final db = await DBHelper().database;
      await db.insert('tb_books', {...book.toMap(), 'id': book.id});
    });
    await mount(t, ready: false, initial: initial, resume: resume);
    await t.runAsync(() async {
      if (storedBeforeLoad != null) {
        final db = await DBHelper().database;
        await db.update('tb_books',
            {'last_read_position': storedBeforeLoad, 'reading_percentage': .2});
      }
      web.relocate(0, firstPage);
      await web.handlers['onLoadEnd']!([
        {
          'initialTarget': {
            'resolved': true,
            'cfi': 'cfi-0.39',
            'fraction': .39
          }
        }
      ]);
    });
    await t.pumpAndSettle();
  }

  Future<void> stored(WidgetTester t, String cfi, double percent) async {
    await t.runAsync(() async {
      final row = await bookDao.selectBookById(book.id);
      expect(row.lastReadPosition, cfi);
      expect(row.readingPercentage, percent);
    });
  }

  testWidgets(
      'EPUB restore and passive reflow never write back a different screen range',
      (t) async {
    await startReading(t);
    await stored(t, 'remote', .42);
    await t.runAsync(() async {
      await web.handlers['onReadingPosition']!([
        {'seekId': 73, 'cfi': 'stale', 'percentage': .9}
      ]);
      web.relocate(0, .37);
      await flushReadingBeforeWindowClose();
      await epubPlayerKey.currentState!.saveReadingProgress();
    });
    expect(epubPlayerKey.currentState!.percentage, .37);
    await stored(t, 'remote', .42);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('shelf'), findsOneWidget);
    await stored(t, 'remote', .42);
  }, skip: !Platform.isLinux);

  Future<void> move(WidgetTester t, double fraction) async {
    await t.runAsync(() async {
      web.relocate(0, fraction);
      await web.handlers['onReadingPosition']!([
        {'cfi': 'point-$fraction', 'percentage': fraction}
      ]);
    });
  }

  testWidgets(
      'EPUB first page, background, passive reflow, and immediate system back',
      (t) async {
    await startReading(t, last: '');
    await stored(t, 'cfi-0.39', .39);
    await move(t, .57);
    await t.runAsync(() async {
      await web.handlers['onReadingPosition']!([
        {'cfi': 'invalid', 'percentage': double.nan}
      ]);
    });
    web.relocate(0, .66);
    readingPageKey.currentState!
        .didChangeAppLifecycleState(AppLifecycleState.paused);
    await stored(t, 'point-0.57', .57);
    readingPageKey.currentState!
        .didChangeAppLifecycleState(AppLifecycleState.resumed);
    // Do not await SQLite or add an artificial delay between navigation and back.
    web.relocate(0, 1);
    final saving = web.handlers['onReadingPosition']!([
      {'cfi': 'end-of-book', 'percentage': 1}
    ]);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await t.runAsync(() async {
      await saving;
    });
    expect(find.text('shelf'), findsOneWidget);
    await stored(t, 'end-of-book', 1);
  }, skip: !Platform.isLinux);

  testWidgets(
      'EPUB accepting a verified quotation continues here but previewing never commits',
      (t) async {
    await startReading(t, initial: 'quoted');
    await move(t, .7);
    await stored(t, 'remote', .42);
    final player = epubPlayerKey.currentState!;
    final missed = player.goToCfiVerified('missing', 'absent');
    web.relocate(0, .01);
    web.seeks.last.complete(const EpubJavaScriptResult(value: null));
    expect(await missed, isFalse);
    await stored(t, 'remote', .42);
    await t.runAsync(() async {
      final hit = player.goToCfiVerified('found', 'matching');
      web.seeks.last.complete(const EpubJavaScriptResult(
          value: {'resolved': true, 'cfi': 'verified', 'fraction': .55}));
      expect(await hit, isTrue);
    });
    web.relocate(0, .47);
    await stored(t, 'verified', .55);
    await move(t, .66);
    await stored(t, 'point-0.66', .66);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
  }, skip: !Platform.isLinux);

  testWidgets(
      'EPUB explicit citation launch and new progress during passive viewing',
      (t) async {
    await startReading(t, initial: 'search-hit', resume: true);
    await stored(t, 'cfi-0.39', .39);
    await t.runAsync(() async {
      expect(
          await bookDao.updateReadingProgress(
              bookId: book.id,
              expectedFilePath: book.filePath,
              lastReadPosition: 'peer',
              readingPercentage: .82,
              updateTime: DateTime.now()),
          isTrue);
      expect(await bookDao.recordReadingOpen(book, DateTime.now()), isFalse);
    });
    web.relocate(0, .44);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await stored(t, 'peer', .82);
  }, skip: !Platform.isLinux);

  testWidgets(
      'EPUB promoted comparison keeps its original anchor across relayout',
      (t) async {
    await startReading(t, resume: true, storedBeforeLoad: 'old');
    web.relocate(0, .31);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await stored(t, 'remote', .42);
  }, skip: !Platform.isLinux);

  testWidgets('EPUB one-screen first open counts as finished', (t) async {
    await startReading(t, last: '', firstPage: 1);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await stored(t, 'cfi-1.0', 1);
  }, skip: !Platform.isLinux);

  testWidgets(
      'EPUB first layout does not overwrite peer progress received while loading',
      (t) async {
    await startReading(t, last: '', storedBeforeLoad: 'peer');
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await stored(t, 'peer', .2);
  }, skip: !Platform.isLinux);

  testWidgets('Android opens a shelf book in place without moving its neighbours',
      (t) async {
    await t.runAsync(() async {
      final db = await DBHelper().database;
      await db.insert('tb_books', {...book.toMap(), 'id': book.id});
      await File(book.fileFullPath).create(recursive: true);
    });
    final neighbour = book.copyWith(id: 2, title: 'Neighbour');
    await mountShelf(t, child: Row(children: [
      for (final item in [book, neighbour])
        SizedBox(width: 150, height: 320, child: BookItem(book: item)),
    ]));
    final first = find.byType(BookCover).first;
    final second = find.byType(BookCover).last;
    final origin = t.getRect(first);
    final untouched = t.getRect(second);
    await t.tap(first);
    for (var i = 0; i < 80 && readingPageKey.currentState == null; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump();
    }
    expect(readingPageKey.currentState, isNotNull);
    await t.pump(const Duration(milliseconds: 80));
    final enlarged = t.getRect(first);
    expect(enlarged.center.dx, closeTo(origin.center.dx, .01));
    expect(enlarged.center.dy, closeTo(origin.center.dy, .01));
    expect(enlarged.width, greaterThan(origin.width));
    expect(enlarged.width, lessThanOrEqualTo(origin.width * 1.06));
    expect(t.getRect(second), untouched);
    expect(find.byType(BookCover), findsNWidgets(2));
    expect(find.byKey(const ValueKey('reader-opening-paper')), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(t.getRect(first), origin);
    expect(t.getRect(second), untouched);
    expect(readingPageKey.currentState, isNull);
    expect(t.takeException(), isNull);
  }, skip: !Platform.isLinux);

  testWidgets('EPUB illustration opens once and returns to the same viewport',
      (t) async {
    await startReading(t);
    final player = epubPlayerKey.currentState!;
    final page = t.getRect(find.byType(EpubWebView));
    final position = player.percentage;
    final image = web.handlers['onImageClick']!;
    const uri = 'data:image/png;base64,'
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk'
        '+A8AAQUBAScY42YAAAAASUVORK5CYII=';
    for (final disabled in [false, true]) {
      reduced.value = disabled;
      await t.pumpAndSettle();
      image([uri]);
      image([uri]);
      await t.pump();
      await t.pump(const Duration(milliseconds: 80));
      expect(find.byType(ImageViewer, skipOffstage: false), findsOneWidget);
      expect(find.descendant(
          of: find.byType(ImageViewer),
          matching: find.byType(CircularProgressIndicator)), findsNothing);
      if (disabled) {
        await t.binding.handlePopRoute();
      } else {
        await t.tap(find.descendant(
            of: find.byType(ImageViewer), matching: find.byIcon(Icons.close)));
      }
      await t.pumpAndSettle();
      expect(find.byType(ImageViewer, skipOffstage: false), findsNothing);
      expect(route.isCurrent, isTrue);
      expect(epubPlayerKey.currentState, same(player));
      expect(t.getRect(find.byType(EpubWebView)), page);
      expect(player.percentage, position);
    }
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    image([uri]);
    await t.pumpAndSettle();
    expect(find.byType(ImageViewer), findsNothing);
    expect(find.text('shelf'), findsOneWidget);
    expect(t.takeException(), isNull);
  }, skip: !Platform.isLinux);

  testWidgets('Immersive EPUB keeps Android Back available through the drawer exit', (t) async {
    final bars = <String>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform,
        (call) async {
      if (call.method == 'SystemChrome.setEnabledSystemUIOverlays') {
        bars.add((call.arguments as List).isEmpty ? 'hidden' : 'shown');
      } else if (call.method == 'SystemChrome.setEnabledSystemUIMode') {
        bars.add(call.arguments as String);
      }
      return null;
    });
    addTearDown(() => t.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await mount(t);
    final reader = readingPageKey.currentState!;
    final rect = t.getRect(find.byType(EpubWebView));
    const visible = 'SystemUiMode.edgeToEdge';
    expect(bars.last, 'hidden');
    final channel = SystemChannels.backGesture;
    Future<void> gesture(String name) async {
      await t.binding.defaultBinaryMessenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall(name, {
            'touchOffset': [5.0, 180.0], 'progress': .36, 'swipeEdge': 0,
          })),
          null);
      await t.pump(const Duration(milliseconds: 16));
    }
    for (final fromChrome in [false, true]) {
      if (fromChrome) {
        reader.showBottomBar();
        await t.pumpAndSettle();
        expect(bars.last, visible);
      }
      final previous = bars.length;
      await reader.tocHandler();
      await t.pumpAndSettle();
      expect(bars.last, visible);
      expect(bars.skip(previous), isNot(contains('hidden')));
      expect(t.getRect(find.byType(EpubWebView)), rect);
      final notes = ProviderScope.containerOf(t.element(find.byType(TocWidget)), listen:false);
      for (var i = 0; i < 80 && notes.read(bookNotesControllerProvider(book)).isLoading; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
        await t.pump();
      }
      await gesture('startBackGesture');
      await gesture('cancelBackGesture');
      await t.pumpAndSettle();
      expect(reader.directoryOpen, isTrue);
      expect(bars.last, visible);
      await gesture('startBackGesture');
      await gesture('commitBackGesture');
      await t.pump(const Duration(milliseconds: 40));
      expect(reader.directoryOpen, isTrue);
      expect(bars.last, visible);
      await t.pumpAndSettle();
      expect(reader.directoryOpen, isFalse);
      expect(bars.last, 'hidden');
      expect(t.getRect(find.byType(EpubWebView)), rect);
    }
    Prefs().saveHideStatusBar(false);
    reader.showBottomBar();
    await t.pumpAndSettle();
    await reader.tocHandler();
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(bars.last, visible);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('shelf'), findsOneWidget);
    expect(t.takeException(), isNull);
  }, skip: !Platform.isLinux);

  testWidgets('EPUB blocks pending wheel, bridge clicks and keys through drawer exit', (t) async {
    await mount(t);
    final page = readingPageKey.currentState!;
    final player = epubPlayerKey.currentState!;
    final before = player.cfi;
    final turns = web.scripts.where((s) => s.contains('nextPage();') || s.contains('prevPage();'));
    final count = turns.length;
    final tap = web.handlers['onClick']!;
    final point = [<String, dynamic>{'x':.89, 'y':.42}];
    player.pageInput.onSignal(const PointerScrollEvent(scrollDelta: Offset(0, 100)));
    await page.tocHandler();
    expect(page.directoryOpen, isTrue);
    tap(point);
    await t.pumpAndSettle();
    expect(find.byType(TocWidget), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
    tap(point);
    web.handlers['onImageClick']!(['data:image/png;base64,']);
    await t.pump();
    expect(find.byType(ImageViewer, skipOffstage: false), findsNothing);
    expect(turns, hasLength(count));
    final notes = ProviderScope.containerOf(t.element(find.byType(TocWidget)), listen:false);
    for (var i = 0; i < 80 && notes.read(bookNotesControllerProvider(book)).isLoading; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
      await t.pump();
    }
    await t.binding.handlePopRoute();
    await t.pump();
    await t.pump(const Duration(milliseconds: 45));
    expect(page.directoryOpen, isTrue);
    tap(point);
    await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(player.mounted, isTrue);
    expect(page.directoryOpen, isFalse);
    expect(player.cfi, before);
    expect(turns, hasLength(count));
    expect(web.scripts.where((s)=>s.contains('setReaderDrawerOpen')), [
      'window.setReaderDrawerOpen?.(true);', 'window.setReaderDrawerOpen?.(false);'
    ]);
    tap(point);
    expect(turns, hasLength(count+1));
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('shelf'), findsOneWidget);
  }, skip: !Platform.isLinux);

  testWidgets('EPUB opening, bars, drawer, selection and panes consume one back at a time', (t) async {
    await mount(t);
    final page = readingPageKey.currentState!;
    final player = epubPlayerKey.currentState!;
    final view = find.byType(EpubWebView);
    final viewport = t.getRect(view);
    final fab = t.state(find.byType(TtsFab));
    Future<void> back() async {
      expect(route.popGestureEnabled, isFalse);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(epubPlayerKey.currentState, same(player));
      expect(t.takeException(), isNull);
    }

    page.showBottomBar();
    await t.pump();
    await t.pump(const Duration(milliseconds: 64));
    final toolbar = find.byType(AppBar);
    final opening = t.getTopLeft(toolbar).dy;
    expect(opening, lessThan(0));
    expect(t.getRect(view), viewport);
    page.hideBottomBar();
    await t.pump();
    await t.pump(const Duration(milliseconds: 16));
    expect(t.getTopLeft(toolbar).dy, lessThan(opening));
    expect(t.getRect(view), viewport);
    page.showBottomBar();
    await t.pumpAndSettle();
    await t.runAsync(() async {
      final showing = page.styleHandler();
      page.progressHandler();
      await showing;
    });
    await t.pumpAndSettle();
    expect(find.byType(StyleWidget), findsNothing);
    await back();
    expect(find.byType(ReaderProgressBar), findsOneWidget);
    await back();
    expect(toolbar, findsNothing);
    expect(t.state(find.byType(TtsFab)), same(fab));
    expect(t.getRect(view), viewport);

    page.showBottomBar();
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.toc));
    await t.pumpAndSettle();
    expect(find.byType(TocWidget), findsOneWidget);
    final notes = ProviderScope.containerOf(t.element(find.byType(TocWidget)),listen:false);
    for (var i=0;i<80 && notes.read(bookNotesControllerProvider(book)).isLoading;i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
      await t.pump();
    }
    expect(notes.read(bookNotesControllerProvider(book)).hasValue,isTrue);
    await back();
    expect(find.byType(TocWidget), findsNothing);
    await web.handlers['onFootnoteOpen']!([]);
    await showContextMenu(player, .1, .2, .5, .25, 'A selection.', 'anchor', null, true, Axis.horizontal);
    await t.pumpAndSettle();
    await back();
    expect(player.hasSelection, isFalse);
    expect(web.scripts.where((s)=>s.contains('closeFootNote')), isEmpty);
    await back();
    expect(web.scripts.where((s)=>s.contains('closeFootNote')), hasLength(1));
    await web.handlers['onFootnoteClose']!([]);
    await player.toggleReadingFocus();
    await t.pumpAndSettle();
    expect(player.focusedReading, isTrue);
    await back();
    expect(player.focusedReading, isFalse);
    page.openNoteReference(book, 'reference-cfi');
    await t.pumpAndSettle();
    expect(find.byType(ReferenceToolbar), findsOneWidget);
    await back();
    expect(find.byType(ReferenceToolbar), findsNothing);
    await page.showAiChat();
    await t.pump();
    await t.pump(const Duration(milliseconds: 60));
    expect(find.byType(AiChatStream), findsOneWidget);
    await back();
    expect(find.byType(AiChatStream), findsNothing);
    expect(wake.toggles, [true]);
    expect(route.popGestureEnabled, isTrue);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('shelf'), findsOneWidget);
    expect(wake.toggles, [true, false]);
  }, skip: !Platform.isLinux);

  testWidgets('EPUB bridge combines style writes, rejects stale locations and accepts the actual page', (t) async {
    await mount(t);
    final player = epubPlayerKey.currentState!;
    final view = find.byType(EpubWebView);
    final initial = t.widget<EpubWebView>(view).url;
    expect(jsonDecode(Uri.parse(initial).queryParameters['style']!)['reduceMotion'],false);
    web.scripts.clear();
    for(var i=1;i<=20;i++) {
      player.changeStyle(BookStyle(fontSize:i/10));
    }
    player.changeBgimgEffect();
    await t.pump();
    expect(web.scripts, hasLength(1));
    expect(web.scripts.single, contains('"fontSize":2.0'));
    player.changeStyle(BookStyle(fontSize:2));
    await t.pump();
    expect(web.scripts, hasLength(1));
    for(final disabled in [true,false]) {
      reduced.value=disabled;
      await t.pumpAndSettle();
      expect(web.scripts.last, contains('"reduceMotion":$disabled'));
      expect(t.widget<EpubWebView>(view).url,initial);
    }
    final first = player.goToPercentage(.7);
    final second = player.goToPercentage(.4);
    web.relocate(1,.68);
    web.seeks.first.complete(const EpubJavaScriptResult(value:false));
    await first;
    expect(player.cfi,isEmpty);
    var done=false;
    web.seeks.last.complete(const EpubJavaScriptResult(value:true));
    unawaited(second.then((_)=>done=true));
    await t.pump();
    expect(done,isFalse);
    web.relocate(2,.37);
    await second;
    expect(player.percentage,.37);
    web.relocate(1,.68);
    expect(player.cfi,'cfi-0.37');
    final failed=player.goToPercentage(.9);
    web.seeks.last.complete(const EpubJavaScriptResult(value:false));
    await expectLater(failed,throwsStateError);
    expect(player.percentage,.37);
    // A failed seek that never updated JS activeSeekId must not brick later page turns.
    web.relocate(2,.41);
    expect(player.cfi,'cfi-0.41');
    expect(player.percentage,.41);
    // Earlier obsolete seekIds remain ignored.
    web.relocate(1,.68);
    expect(player.cfi,'cfi-0.41');
    await t.pumpAndSettle();
    expect(wake.toggles,[true]);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(t.takeException(),isNull);
  },skip:!Platform.isLinux);
}
