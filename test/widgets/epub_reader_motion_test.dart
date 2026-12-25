import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/webView/epub_webview.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:anx_reader/widgets/context_menu/context_menu.dart';
import 'package:anx_reader/widgets/reading_page/progress_widget.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:anx_reader/widgets/reading_page/side_by_side.dart';
import 'package:anx_reader/widgets/reading_page/toc_widget.dart';
import 'package:anx_reader/widgets/reading_page/tts_fab.dart';
import 'package:flutter/material.dart';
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
  final book = Book.mock().copyWith(filePath: 'file/sample.txt');
  setUp(() async {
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

  Future<void> mount(WidgetTester t, {bool ready = true}) async {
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
      home: const Scaffold(body: Text('shelf')),
    )));
    await t.pumpAndSettle();
    route = ReaderRoute<void>(cover: null, paper: Colors.white,
      builder: (_) => ReadingPage(key: readingPageKey, book: book, cfi:'preview',initialThemes: const []));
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
