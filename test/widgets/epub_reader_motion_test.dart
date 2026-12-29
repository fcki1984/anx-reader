import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey, flushReadingBeforeWindowClose;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/providers/book_toc.dart' show bookTocProvider;
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/page/book_player/image_viewer.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/webView/epub_webview.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:anx_reader/widgets/context_menu/context_menu.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:anx_reader/widgets/reading_page/notes_widget.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:anx_reader/enums/ai_chat_display_mode.dart';
import 'package:anx_reader/enums/hint_key.dart';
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

import 'reader_bars_probe.dart';
import 'reader_history_fixture.dart';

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
  Map<String, String>? adjustment;
  @override
  Future<dynamic> evaluate(String source) async {
    scripts.add(source);
    if (source.contains('adjustReaderSelection(')) return adjustment;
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

  Future<void> mountShelf(WidgetTester t, {Widget child = const Text('shelf'),
      bool emptyChat = false}) async {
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
    await t.pumpWidget(ProviderScope(overrides: [
      if (emptyChat) aiHistoryProvider.overrideWith((_) => EmptyReaderHistory()),
    ], child: MaterialApp(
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

  Future<void> mount(WidgetTester t, {bool ready = true, String? initial = 'preview',
      bool resume = false, bool emptyChat = false, Size? size, String? targetText}) async {
    await mountShelf(t, emptyChat: emptyChat);
    if (size != null) {
      t.view.physicalSize = size;
      await t.pump();
    }
    route = ReaderRoute<void>(cover: null, paper: Colors.white,
      builder: (_) => ReadingPage(key: readingPageKey, book: book, cfi: initial,
          resumeAtCfi: resume, targetText: targetText, initialThemes: const []));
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

  EpubWebView page(WidgetTester t) =>
      t.widget<EpubWebView>(find.byType(EpubWebView));

  Future<void> retryPage(WidgetTester t) async {
    final retry = find.byType(WebViewInterrupted);
    expect(retry, findsOneWidget);
    expect(find.byType(EpubWebView), findsNothing);
    expect(find.byKey(const ValueKey('reader-opening-paper')), findsNothing);
    await t.tap(find.text(L10n.of(t.element(retry)).commonRetry));
    await t.pumpAndSettle();
    expect(retry, findsNothing);
  }

  testWidgets('failed EPUB position keeps the old progress and retry target',
      (t) async {
    const saved = 'epubcfi(/6/4!/4/9000/1:1)';
    book = book.copyWith(
        filePath: 'file/sample.epub',
        lastReadPosition: saved,
        readingPercentage: .42);
    await t.runAsync(() async {
      final db = await DBHelper().database;
      await db.insert('tb_books', {...book.toMap(), 'id': book.id});
    });
    await mount(t, ready: false, initial: null);
    final old = web;
    await old.handlers['onOpeningError']!([
      {'code': 'ANX_POSITION_UNAVAILABLE'}
    ]);
    await t.pumpAndSettle();
    expect(epubPlayerKey.currentState!.ready, isFalse);
    final strings = L10n.of(t.element(find.byType(WebViewInterrupted)));
    expect(find.text(strings.readerPositionUnavailable), findsOneWidget);
    await old.handlers['onLoadEnd']!([]);
    await old.handlers['onReadingPosition']!([
      {'cfi': 'wrong-first-page', 'percentage': 0}
    ]);
    await stored(t, saved, .42);
    await retryPage(t);
    expect(Uri.parse(page(t).url).queryParameters['initialCfi'],
        jsonEncode(saved));
    web = _Web();
    await page(t).onWebViewCreated(web);
    await web.handlers['onOpeningError']!([
      {'code': 'ANX_OPEN_FAILED'}
    ]);
    await t.pumpAndSettle();
    expect(find.text(strings.readerOpenFailed), findsOneWidget);
    expect(find.text(strings.readerOpenFromStart), findsNothing);
    final back = MaterialLocalizations.of(
            t.element(find.byType(WebViewInterrupted)))
        .backButtonTooltip;
    await t.tap(find.text(back));
    await t.pumpAndSettle();
    expect(find.text('shelf'), findsOneWidget);
    await stored(t, saved, .42);
  }, skip: !Platform.isLinux);

  for (final reference in [false, true]) {
    testWidgets('EPUB recovery after invalid ${reference ? 'citation' : 'saved position'} waits for a deliberate turn',
        (t) async {
      const bad = 'epubcfi(/6/4!/4/9000/1:1)';
      final saved = reference ? 'epubcfi(/6/2!/4/2/1:4)' : bad;
      book = book.copyWith(
          filePath: 'file/sample.epub',
          lastReadPosition: saved,
          readingPercentage: .42);
      await t.runAsync(() async {
        final db = await DBHelper().database;
        await db.insert('tb_books', {...book.toMap(), 'id': book.id});
      });
      await mount(t, ready: false, initial: reference ? bad : null,
          resume: reference, targetText: reference ? 'obsolete text' : null);
      await web.handlers['onOpeningError']!([
        {'code': 'ANX_POSITION_UNAVAILABLE'}
      ]);
      await t.pumpAndSettle();
      final strings = L10n.of(t.element(find.byType(WebViewInterrupted)));
      expect(find.text(strings.readerRecoveryNotice), findsOneWidget);
      await t.tap(find.text(reference
          ? strings.readerReturnToSaved
          : strings.readerOpenFromStart));
      await t.pumpAndSettle();
      final params = Uri.parse(page(t).url).queryParameters;
      expect(params['initialCfi'], jsonEncode(reference ? saved : ''));
      expect(params['initialTargetText'], 'null');
      web = _Web();
      await page(t).onWebViewCreated(web);
      await t.runAsync(() async {
        web.relocate(0, .04);
        await web.handlers['onLoadEnd']!([
          {'initialTarget': reference
              ? {'resolved': true, 'cfi': 'other-layout', 'fraction': .04}
              : null}
        ]);
        web.relocate(0, .07);
        await epubPlayerKey.currentState!.saveReadingProgress();
      });
      await t.pumpAndSettle();
      await stored(t, saved, .42);
      await move(t, .14);
      await stored(t, 'point-0.14', .14);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await stored(t, 'point-0.14', .14);
    }, skip: !Platform.isLinux);
  }

  testWidgets('a failed first frame reveals retry and preserves the preview',
      (t) async {
    await mount(t, ready: false);
    final attempt = page(t);
    web.relocate(0, .87);
    attempt.onRendererLost();
    await t.pumpAndSettle();
    final old = web;
    await old.handlers['onLoadEnd']!([]);
    expect(epubPlayerKey.currentState!.ready, isFalse);
    await retryPage(t);
    expect(page(t).url, attempt.url);
    expect(Uri.parse(page(t).url).queryParameters['initialCfi'], '"preview"');
    web = _Web();
    await page(t).onWebViewCreated(web);
    await attempt.onWebViewCreated(old);
    expect(epubPlayerKey.currentState!.webViewController, same(web));
    attempt.onRendererLost();
    await t.pump();
    expect(find.byType(EpubWebView), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('shelf'), findsOneWidget);
  }, skip: !Platform.isLinux);

  testWidgets('renderer loss preserves progress and rejects stale events',
      (t) async {
    await startReading(t);
    await move(t, .57);
    final attempt = page(t);
    final old = web;
    attempt.onRendererLost();
    await t.pumpAndSettle();
    await stored(t, 'point-0.57', .57);
    await retryPage(t);
    expect(Uri.parse(page(t).url).queryParameters['initialCfi'], '"cfi-0.57"');
    web = _Web();
    await page(t).onWebViewCreated(web);
    await t.runAsync(() async {
      web.relocate(0, .56);
      await web.handlers['onLoadEnd']!([]);
      old.relocate(0, .88);
      await old.handlers['onReadingPosition']!([
        {'cfi': 'stale-event', 'percentage': .88}
      ]);
      await old.handlers['onPushState']!([
        {'canGoBack': true, 'canGoForward': true}
      ]);
    });
    await t.pumpAndSettle();
    expect(epubPlayerKey.currentState!.ready, isTrue);
    expect(epubPlayerKey.currentState!.showHistory, isFalse);
    expect(epubPlayerKey.currentState!.percentage, .56);
    await stored(t, 'point-0.57', .57);
    await move(t, .75);
    await stored(t, 'point-0.75', .75);
    page(t).onRendererLost();
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('shelf'), findsOneWidget);
    await stored(t, 'point-0.75', .75);
  }, skip: !Platform.isLinux);

  testWidgets('an interrupted external page needs one explicit retry', (t) async {
    await mountShelf(t);
    late VoidCallback lose;
    int lostCount = 0;
    navigatorKey.currentState!.push(MaterialPageRoute<void>(
      builder: (_) => Scaffold(
        body: RetryableLibraryWebView(
          onLost: () => lostCount++,
          builder: (_, fail) {
            lose = fail;
            return const Text('selection result');
          },
        ),
      ),
    ));
    await t.pumpAndSettle();
    final stale = lose;
    lose();
    stale();
    await t.pumpAndSettle();
    expect(find.text('selection result'), findsNothing);
    expect(lostCount, 1);
    await retryPage(t);
    stale();
    await t.pumpAndSettle();
    expect(find.text('selection result'), findsOneWidget);
    expect(lostCount, 1);
  }, skip: !Platform.isLinux);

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

  // A real outline row subscribes to notes. An empty outline correctly
  // has no subscription and an auto-disposed read cannot await loading.
  void mountChapter(BuildContext context) {
    ProviderScope.containerOf(context, listen: false)
        .read(bookTocProvider.notifier).setToc([
      TocItem(id: 'ch1', href: 'ch1.xhtml', label: 'Chapter One',
          subitems: const [], level: 0, startPage: 1, startPercentage: 0),
    ]);
  }

  testWidgets('Immersive EPUB keeps Android Back available through the drawer exit', (t) async {
    final bars = statusVisibility(t);
    await mount(t);
    final reader = readingPageKey.currentState!;
    mountChapter(reader.context);
    final rect = t.getRect(find.byType(EpubWebView));
    expect(bars.last, isFalse);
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
    final player = epubPlayerKey.currentState!;
    final initial = player.cfi;
    final before = bars.length;
    await gesture('startBackGesture');
    expect(route.animation!.value, closeTo(.64, .001));
    await gesture('cancelBackGesture');
    await t.pumpAndSettle();
    expect(bars.length, before);
    expect(epubPlayerKey.currentState, same(player));
    expect(player.cfi, initial);
    expect(t.getRect(find.byType(EpubWebView)), rect);
    for (final fromChrome in [false, true]) {
      if (fromChrome) {
        reader.showBottomBar();
        await t.pumpAndSettle();
        expect(bars.last, isTrue);
      }
      final previous = bars.length;
      await reader.tocHandler();
      await t.pumpAndSettle();
      expect(bars.last, isFalse);
      expect(bars.skip(previous), fromChrome ? [false] : isEmpty);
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
      expect(bars.last, isFalse);
      await gesture('startBackGesture');
      await gesture('commitBackGesture');
      await t.pump(const Duration(milliseconds: 40));
      expect(reader.directoryOpen, isTrue);
      expect(bars.last, isFalse);
      await t.pumpAndSettle();
      expect(reader.directoryOpen, isFalse);
      expect(bars.skip(previous), fromChrome ? [false] : isEmpty);
      expect(bars.last, isFalse);
      expect(t.getRect(find.byType(EpubWebView)), rect);
    }
    Prefs().saveHideStatusBar(false);
    reader.showBottomBar();
    await t.pumpAndSettle();
    await reader.tocHandler();
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(bars.last, isTrue);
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

  const anchorA = 'epubcfi(/6/2!/4/2:5)';
  const anchorB = 'epubcfi(/6/2!/4/2:0,/1:0,/1:16)';
  final desktop = TargetPlatformVariant.only(TargetPlatform.windows);
  final thought = find.byType(ThoughtSheet);
  final editor = find.descendant(of: thought, matching: find.byType(TextField));
  final notes = find.byType(ReadingNotes);
  final view = find.byType(EpubWebView);
  final toc = find.byType(TocWidget);

  Future<void> waitForReader(WidgetTester t, bool Function() ready) async {
    for (var i = 0; i < 80; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
      await t.pump(const Duration(milliseconds: 35));
      if (ready()) return;
    }
    fail('Reader did not settle');
  }

  Future<void> writeThought(WidgetTester t,
      {String anchor = anchorA, String text = 'excerpt'}) async {
    await showContextMenu(epubPlayerKey.currentState!, .1, .2, .5, .25, text,
        anchor, null, false, Axis.horizontal);
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.edit_note_rounded));
    await waitForReader(t, () => editor.evaluate().isNotEmpty &&
        find.descendant(of: thought, matching: find.byType(CircularProgressIndicator))
            .evaluate().isEmpty);
    await t.pumpAndSettle();
  }

  Future<void> leaveReader(WidgetTester t) async {
    for (var i = 0; i < 6 && readingPageKey.currentState != null; i++) {
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
    }
    expect(find.text('shelf'), findsOneWidget);
    expect(t.takeException(), isNull);
  }

  testWidgets('Android tablet keeps the EPUB and draft when its side panel becomes an overlay',
      (t) async {
    await mount(t, size: const Size(1280, 800));
    final page = readingPageKey.currentState!;
    final player = epubPlayerKey.currentState!;
    final bookView = t.element(view);
    mountChapter(page.context);
    await writeThought(t);
    expect(find.byType(ReaderPanel), findsNothing);
    expect(t.getRect(view).overlaps(t.getRect(thought)), isFalse);
    expect(t.getSize(find.byKey(const ValueKey('reader-tool-divider'))).width,
        greaterThanOrEqualTo(24));
    await t.enterText(editor, 'tablet draft');
    final draft = t.widget<TextField>(editor).controller!;
    draft.selection = const TextSelection.collapsed(offset: 4);
    await t.pump();
    final initial = t.getRect(view);
    t.view.viewInsets = const FakeViewPadding(bottom: 270);
    await t.pump();
    expect(t.getRect(view), initial);
    expect(t.getRect(editor).bottom, lessThanOrEqualTo(530));
    t.view.resetViewInsets();
    t.view.physicalSize = const Size(680, 890);
    await t.pumpAndSettle();
    expect(t.getSize(view).width, 680);
    expect(t.getRect(view).overlaps(t.getRect(thought)), isTrue);
    expect(t.widget<TextField>(editor).controller, same(draft));
    expect(draft.selection.extentOffset, 4);
    await page.tocHandler();
    await waitForReader(t, () => toc.evaluate().isNotEmpty);
    expect(thought, findsNothing);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(toc, findsNothing);
    expect(thought, findsOneWidget);
    t.view.physicalSize = const Size(1280, 800);
    await t.pumpAndSettle();
    expect(t.getRect(view), initial);
    expect(draft.text, 'tablet draft');
    expect(t.element(view), same(bookView));
    expect(epubPlayerKey.currentState, same(player));
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(thought, findsNothing);
    expect(t.element(view), same(bookView));
    await leaveReader(t);
  }, skip: !Platform.isLinux, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Android short landscape EPUB chat respects automatic and explicit split',
      (t) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    await mount(t, emptyChat: true, size: const Size(820, 390));
    final page = readingPageKey.currentState!;
    final before = t.getRect(view);
    await page.showAiChat();
    await waitForReader(t, () => find.byType(AiChatStream).evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byType(ReaderPanel), findsOneWidget);
    expect(t.getRect(view), before);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    Prefs().aiChatDisplayMode = AiChatDisplayMode.split;
    await page.showAiChat();
    await waitForReader(t, () => find.byType(AiChatStream).evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byType(ReaderPanel), findsNothing);
    expect(t.getSize(view).width, lessThan(before.width));
    await leaveReader(t);
  }, skip: !Platform.isLinux, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Windows EPUB writes to the reselected original after expanding a range',
      (t) async {
    await startReading(t);
    t.view.physicalSize = const Size(1400, 850);
    await t.pump();
    await writeThought(t);
    web.adjustment = {'text': 'A longer excerpt.', 'cfi': anchorB};
    await t.enterText(editor, 'draft on B');
    await t.tap(find.text(L10n.of(t.element(thought)).selectionSentence));
    await waitForReader(t, () => find.text('A longer excerpt.').evaluate().isNotEmpty);
    final state = t.state(thought);
    await t.tap(find.byKey(const ValueKey('reader-tab-notes')));
    await t.pump();
    t.view.physicalSize = const Size(700, 500);
    await t.pump();
    await t.tap(find.byKey(const ValueKey('reader-tab-thoughts')));
    await t.pump();
    expect(t.state(thought), same(state));
    expect(find.text('A longer excerpt.'), findsOneWidget);
    expect(t.widget<TextField>(editor).controller!.text, 'draft on B');
    await t.tap(find.byKey(const ValueKey('reader-tool-close')));
    await t.pump();
    await writeThought(t);
    expect(find.text('excerpt'), findsOneWidget);
    expect(t.widget<TextField>(editor).controller!.text, isEmpty);
    await t.enterText(editor, 'post on A');
    await t.pump();
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await waitForReader(t, () =>
        t.widget<TextField>(editor).controller!.text.isEmpty &&
        find.text('post on A', findRichText: true).evaluate().isNotEmpty);
    final rows = (await t.runAsync(() => bookNoteDao.selectBookNotesByBookId(
        book.id, includeThoughts: true, anchors: {anchorA, anchorB})))!;
    expect(rows.single.cfi, anchorA);
    expect(rows.single.content, 'excerpt');
    expect(rows.single.readerNote, 'post on A');
    final saved = t.state(thought);
    await t.tap(find.byKey(ValueKey('thought-reply-${rows.single.thoughtId}')));
    await t.pump();
    await t.enterText(editor, 'unfinished reply on A');
    const caret = TextSelection.collapsed(offset: 5);
    t.widget<TextField>(editor).controller!.selection = caret;
    await t.pump();
    await t.tap(find.byKey(const ValueKey('reader-tool-close')));
    await t.pump();
    await writeThought(t);
    expect(t.state(thought), same(saved));
    expect(t.widget<TextField>(editor).controller!.text, 'unfinished reply on A');
    expect(t.widget<TextField>(editor).controller!.selection, caret);
    await t.tap(find.byKey(const ValueKey('reader-tool-close')));
    await t.pump();
    await writeThought(t, anchor: anchorB, text: 'A longer excerpt.');
    expect(t.widget<TextField>(editor).controller!.text, 'draft on B');
    await leaveReader(t);
  }, skip: !Platform.isLinux, variant: desktop);

  testWidgets('Windows EPUB narrow lookup exposes the reference and preserves the draft',
      (t) async {
    await startReading(t);
    await t.runAsync(() async {
      final file = File(book.fileFullPath);
      await file.parent.create(recursive: true);
      await file.writeAsBytes([1]);
    });
    t.view.physicalSize = const Size(700, 500);
    await t.pump();
    final page = readingPageKey.currentState!;
    await writeThought(t);
    final state = t.state(thought);
    await t.enterText(editor, 'lookup draft');
    await t.tap(find.text('excerpt'));
    await t.pumpAndSettle();
    await t.tap(find.text(L10n.of(t.element(thought)).notesOpenSource));
    await waitForReader(t, () => view.evaluate().length == 2);
    await t.pumpAndSettle();
    expect(thought, findsNothing);
    final toolbar = find.byType(ReferenceToolbar);
    expect(toolbar.hitTestable(), findsOneWidget);
    expect(t.getRect(view.last).width, closeTo(349.5, 1));
    expect(t.getRect(view.last).left, greaterThan(t.getRect(view.first).right));
    final reference = t.state<EpubPlayerState>(find.byType(EpubPlayer).last);
    final other = _Web();
    reference.webViewController = other;
    await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
    expect(other.scripts.where((s) => s.contains('nextPage();')), hasLength(1));
    expect(web.scripts.where((s) => s.contains('nextPage();')), isEmpty);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(view, findsOneWidget);
    page.noteHandler();
    await t.pump();
    await t.tap(find.byKey(const ValueKey('reader-tab-thoughts')));
    await t.pump();
    expect(t.state(thought), same(state));
    expect(t.widget<TextField>(editor).controller!.text, 'lookup draft');
    await leaveReader(t);
  }, skip: !Platform.isLinux, variant: desktop);

  testWidgets('Windows EPUB narrow chapter jump clears overlays while Escape restores the previous tool',
      (t) async {
    await mount(t);
    t.view.physicalSize = const Size(700, 500);
    final page = readingPageKey.currentState!;
    mountChapter(page.context);
    page.noteHandler();
    await t.pump();
    final previous = t.element(notes);
    final container = ProviderScope.containerOf(previous, listen: false);
    await waitForReader(t, () => container.read(bookNotesControllerProvider(book)).hasValue);
    await page.tocHandler();
    await t.pump();
    expect(notes, findsNothing);
    expect(toc, findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(t.element(notes), same(previous));
    await page.tocHandler();
    await t.pump();
    await t.tap(find.text('Chapter One'));
    await t.pump();
    expect(web.scripts, contains('goToHref("ch1.xhtml")'));
    expect(toc, findsNothing);
    expect(notes, findsNothing);
    await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
    expect(web.scripts.where((s) => s.contains('nextPage();')), hasLength(1));
    page.noteHandler();
    await t.pump();
    expect(t.element(notes), same(previous));
    await leaveReader(t);
  }, skip: !Platform.isLinux, variant: desktop);

  testWidgets('Windows EPUB wheel follows the pointer without taking editor focus',
      (t) async {
    await mount(t, emptyChat: true);
    t.view.physicalSize = const Size(1400, 850);
    await t.pump();
    await writeThought(t);
    final turns = web.scripts.where((s) => s.contains('nextPage();'));
    Future<void> wheel(Finder target) async {
      await t.sendEventToBinding(PointerScrollEvent(
          position: t.getCenter(target), scrollDelta: const Offset(0, 120)));
      await t.pump(const Duration(milliseconds: 100));
    }
    Future<void> checkEditor(Finder field, String text) async {
      await t.enterText(field, text);
      await t.pump();
      final focus = FocusManager.instance.primaryFocus;
      final count = turns.length;
      final value = t.widget<TextField>(field).controller!.value;
      await wheel(field);
      expect(turns, hasLength(count));
      await wheel(view);
      expect(turns, hasLength(count + 1));
      expect(FocusManager.instance.primaryFocus, same(focus));
      expect(t.widget<TextField>(field).controller!.value, value);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await t.sendKeyEvent(LogicalKeyboardKey.space);
      expect(turns, hasLength(count + 1));
    }

    final thread = t.state(thought);
    await checkEditor(editor, 'my notes');
    await t.tap(find.byKey(const ValueKey('reader-tab-chat')));
    final chat = find.byType(AiChatStream);
    final chatEditor = find.descendant(of: chat, matching: find.byType(TextField));
    await waitForReader(t, () => chatEditor.evaluate().isNotEmpty);
    final conversation = t.state(chat);
    await checkEditor(chatEditor, 'my AI draft');
    t.view.physicalSize = const Size(700, 500);
    await t.pump();
    await readingPageKey.currentState!.tocHandler();
    await t.pump();
    expect(chat, findsNothing);
    final search = find.descendant(of: toc, matching: find.byType(TextField));
    await checkEditor(search, 'my search');
    t.view.physicalSize = const Size(1400, 850);
    await t.pump();
    expect(t.state(chat), same(conversation));
    expect(t.widget<TextField>(chatEditor).controller!.text, 'my AI draft');
    await t.tap(find.byKey(const ValueKey('reader-tab-thoughts')));
    await t.pump();
    expect(t.state(thought), same(thread));
    expect(t.widget<TextField>(editor).controller!.text, 'my notes');
    Prefs().pageTurnStyle = PageTurn.scroll;
    final count = turns.length;
    await wheel(view);
    expect(turns, hasLength(count));
    await leaveReader(t);
  }, skip: !Platform.isLinux, variant: desktop);

  testWidgets('Windows EPUB Enter Escape PageDown needs no intervening click',
      (t) async {
    await mount(t);
    final page = readingPageKey.currentState!;
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(page.bottomBarOffstage, isFalse);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(page.bottomBarOffstage, isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
    expect(web.scripts.where((s) => s.contains('nextPage();')), hasLength(1));
    await leaveReader(t);
  }, skip: !Platform.isLinux, variant: desktop);

  testWidgets('Windows EPUB leaves the book interactive and keeps composing and compare state',
      (t) async {
    await mount(t);
    t.view.physicalSize = const Size(1400, 850);
    await t.pump();
    final page = readingPageKey.currentState!;
    final player = epubPlayerKey.currentState!;
    final view = find.byType(EpubWebView);
    final full = t.getRect(view);
    final thought = find.byType(ThoughtSheet);
    final notes = find.byType(ReadingNotes);
    final editor = find.descendant(of: thought, matching: find.byType(TextField));
    final turns = web.scripts.where((s) => s.contains('nextPage();') || s.contains('prevPage();'));
    final count = turns.length;
    expect(thought, findsNothing);
    expect(notes, findsNothing);
    expect(find.byType(TocWidget), findsNothing);
    Future<void> selectPassage() async {
      await showContextMenu(player, .1, .2, .5, .25, 'A selection.',
          'epubcfi(/6/2!/4/2:5)', null, false, Axis.horizontal);
      await t.pumpAndSettle();
      expect(find.byType(SelectionPopup), findsOneWidget);
    }
    await selectPassage();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(player.hasSelection, isFalse);
    expect(turns, hasLength(count));
    await selectPassage();
    await t.tap(find.byIcon(Icons.edit_note_rounded));
    for (var i = 0; i < 10; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(thought, findsOneWidget);
    expect(find.byType(ReaderPanel), findsNothing);
    expect(t.getRect(view).overlaps(t.getRect(thought)), isFalse);
    expect(t.getRect(view).width, lessThan(full.width));
    final dock = t.getRect(view);
    await t.tap(editor);
    await t.pump();
    t.testTextInput.updateEditingValue(const TextEditingValue(
        text: 'ni', selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2)));
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(thought, findsOneWidget);
    expect(t.widget<TextField>(editor).controller!.text, 'ni');
    await t.enterText(editor, 'Desk draft');
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.sendKeyEvent(LogicalKeyboardKey.space);
    await t.pump();
    expect(turns, hasLength(count));
    expect(t.getRect(view), dock);
    t.view.viewInsets = const FakeViewPadding(bottom: 320);
    await t.pump();
    expect(t.getRect(view), dock);
    expect(t.getRect(editor).bottom, lessThanOrEqualTo(530));
    t.view.resetViewInsets();
    await t.pump();
    await t.tap(find.byKey(const ValueKey('reader-tab-notes')));
    await t.pump();
    expect(notes, findsOneWidget);
    expect(thought, findsNothing);
    expect(t.getRect(view), dock);
    await page.tocHandler();
    for (var i = 0; i < 10; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
      await t.pump(const Duration(milliseconds: 50));
    }
    final toc = find.byType(TocWidget);
    expect(toc, findsOneWidget);
    expect(t.getRect(toc).overlaps(t.getRect(view)), isFalse);
    expect(t.getRect(view).overlaps(t.getRect(notes)), isFalse);
    expect(page.directoryOpen, isFalse);
    t.widget<TocWidget>(toc).closeDrawer();
    await t.pump();
    expect(toc, findsOneWidget, reason: 'navigation keeps the pinned sidebar');
    await t.tap(find.byKey(const ValueKey('reader-directory-close')));
    await t.pump();
    await t.tap(find.byKey(const ValueKey('reader-tab-thoughts')));
    await t.pump();
    expect(t.widget<TextField>(editor).controller!.text, 'Desk draft');
    await t.tap(editor);
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(thought, findsNothing);
    expect(t.getRect(view), full);
    await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
    expect(turns, hasLength(count + 1));
    page.openNoteReference(book, 'reference-cfi');
    await t.pump();
    final compare = t.getRect(view.first);
    page.noteHandler();
    await t.pump();
    expect(notes, findsOneWidget);
    expect(t.getRect(view.first), compare);
    expect(view, findsNWidgets(2));
    expect(epubPlayerKey.currentState, same(player));
    expect(t.takeException(), isNull);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(notes, findsNothing);
    expect(view, findsNWidgets(2));
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(view, findsOneWidget);
    Prefs().aiChatDisplayMode = AiChatDisplayMode.popup;
    await page.showAiChat();
    await t.pump();
    expect(find.byType(ReaderPanel), findsOneWidget);
    expect(t.getRect(view), full);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('shelf'), findsOneWidget);
  }, skip: !Platform.isLinux, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('EPUB opening, bars, drawer, selection and panes consume one back at a time', (t) async {
    await mount(t);
    final page = readingPageKey.currentState!;
    mountChapter(page.context);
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

  testWidgets('Android EPUB keeps paper full size and clears navigation once',
      (t) async {
    t.view.viewPadding = t.view.padding = const FakeViewPadding(bottom: 24);
    await mount(t);
    final player = epubPlayerKey.currentState!;
    final view = find.byType(EpubWebView);
    final initial = t.widget<EpubWebView>(view).url;
    final style = jsonDecode(Uri.parse(initial).queryParameters['style']!);
    expect(style['bottomMargin'], BookStyle().bottomMargin);
    expect(style['navigationInset'], 24);
    web.relocate(0, .37);
    await t.pumpAndSettle();

    void checkPaperAndFooter(double bottom) {
      expect(t.getRect(view), const Rect.fromLTWH(0, 0, 800, 600));
      expect(t.widget<EpubWebView>(view).url, initial);
      final row = find.ancestor(
          of: find.text('4/12'), matching: find.byType(Row)).first;
      expect(t.getBottomLeft(row).dy, 600 - bottom);
      expect(t.getBottomLeft(find.text('37.00%')).dy, lessThanOrEqualTo(600 - bottom));
    }

    checkPaperAndFooter(24);
    final zero = BookStyle(bottomMargin: 0);
    await Prefs().saveBookStyleToPrefs(zero);
    web.scripts.clear();
    player.changeStyle(zero);
    await t.pumpAndSettle();
    expect(web.scripts.single, contains('"bottomMargin":0.0'));
    expect(Prefs().bookStyle.bottomMargin, 0);

    web.scripts.clear();
    t.view.viewPadding = t.view.padding = const FakeViewPadding(bottom: 48);
    await t.pumpAndSettle();
    checkPaperAndFooter(48);
    expect(web.scripts.single, 'changeStyle({"navigationInset":48.0})');
    web.scripts.clear();
    // Status bar and keyboard changes must not repaginate the book.
    for (final top in [24.0, 12.0, 0.0]) {
      t.view.viewPadding = FakeViewPadding(top: top, bottom: 48);
      t.view.viewInsets = FakeViewPadding(bottom: top == 12 ? 200 : 0);
      t.view.padding = FakeViewPadding(top: top, bottom: top == 12 ? 0 : 48);
      await t.pumpAndSettle();
      checkPaperAndFooter(48);
    }
    expect(web.scripts.where((s) => s.startsWith('changeStyle(')), isEmpty);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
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
