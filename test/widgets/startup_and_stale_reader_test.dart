import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/page/home_page.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/service/translate/web_view.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:anx_reader/utils/webView/epub_webview.dart';
import 'package:anx_reader/utils/webView/anx_headless_webview.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/context_menu/search_menu.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/visualization_step_tile.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/tags.dart';
import 'package:anx_reader/providers/total_reading_time.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart' show Pdfrx;
import 'package:share_handler/share_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../integration_test/pdf_fixture.dart';
import '../fixtures/embedding_bench/sample_book.dart' show writeEpub;

class _PageController extends Fake implements InAppWebViewController {}

class _WindowsPlatform extends InAppWebViewPlatform {
  final environment = _WebViewEnvironment();

  @override
  PlatformWebViewEnvironment createPlatformWebViewEnvironmentStatic() =>
      environment;

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
      PlatformInAppWebViewWidgetCreationParams params) {
    environment.views.add(params.webViewEnvironment);
    return _WebView(params);
  }

  @override
  PlatformHeadlessInAppWebView createPlatformHeadlessInAppWebView(
      PlatformHeadlessInAppWebViewCreationParams params) {
    environment.headless.add(params.webViewEnvironment);
    environment.headlessCallbacks = params;
    return _Headless(params, environment);
  }
}

class _WebView extends PlatformInAppWebViewWidget {
  _WebView(super.params) : super.implementation();
  @override
  Widget build(BuildContext context) => const SizedBox.expand();
  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();
  @override
  void dispose() {}
}

class _Headless extends PlatformHeadlessInAppWebView {
  _Headless(super.params, this.environment) : super.implementation();
  final _WebViewEnvironment environment;
  bool running = false;
  @override
  Future<void> run() async {
    final start = environment.headlessStart;
    if (start == null) throw StateError('exercise overlay fallback');
    await start.future;
    running = true;
  }

  @override
  Future<void> dispose() async {
    if (running) environment.headlessStops++;
    running = false;
  }
}

class _WebViewEnvironment extends PlatformWebViewEnvironment {
  _WebViewEnvironment()
      : super.implementation(const PlatformWebViewEnvironmentCreationParams());
  final views = <PlatformWebViewEnvironment?>[];
  final headless = <PlatformWebViewEnvironment?>[];
  late PlatformHeadlessInAppWebViewCreationParams headlessCallbacks;
  Completer<void>? headlessStart;
  int headlessStops = 0;
  int checks = 0;
  bool installed = true;
  Completer<void>? creating;
  int disposed = 0;
  String? userDataFolder;

  @override
  Future<String?> getAvailableVersion({String? browserExecutableFolder}) async {
    checks++;
    return installed ? '123.0.0.1' : null;
  }

  @override
  Future<PlatformWebViewEnvironment> create(
      {WebViewEnvironmentSettings? settings}) async {
    userDataFolder = settings?.userDataFolder;
    await creating?.future;
    return this;
  }

  @override
  Future<void> dispose() async => disposed++;
}

class _Shares extends ShareHandlerPlatform {
  final initial = Completer<SharedMedia?>();
  final stream = StreamController<SharedMedia>.broadcast(sync: true);
  int resets = 0;

  @override
  Future<SharedMedia?> getInitialSharedMedia() => initial.future;
  @override
  Stream<SharedMedia> get sharedMediaStream => stream.stream;
  @override
  Future<void> resetInitialSharedMedia() async => resets++;
}

class _Sync extends Notifier<SyncStateModel> implements Sync {
  final started = Completer<void>();
  final finished = Completer<void>();
  final calls = <SyncDirection>[];
  final downloads = <Book>[];
  Completer<bool>? download;

  @override
  SyncStateModel build() => Sync.initialState;

  @override
  Future<void> init() => started.future;

  @override
  Future<void> syncData(
    SyncDirection direction,
    WidgetRef? ref, {
    SyncTrigger trigger = SyncTrigger.auto,
    bool bypassCooldown = false,
  }) async {
    calls.add(direction);
    if (direction == SyncDirection.both) await finished.future;
  }

  @override
  Future<bool> downloadBook(Book book) async {
    downloads.add(book);
    return await download?.future ?? false;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Inspect the real route arguments without mounting a platform WebView.
class _ReaderObserver extends NavigatorObserver {
  final opened = <ReadingPage>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is! ReaderRoute<ReaderDestination>) return;
    opened.add(route.builder(navigator!.context) as ReadingPage);
    scheduleMicrotask(() => navigator!.removeRoute(route));
  }
}

class _Shelf extends BookList {
  @override
  Future<List<List<Book>>> build() async => [];
  @override
  Future<void> refresh() async {}
}

SharedMedia _media(List<File> files) => SharedMedia(attachments: [
      null,
      SharedAttachment(path: '', type: SharedAttachmentType.file),
      for (final file in files)
        SharedAttachment(path: file.path, type: SharedAttachmentType.file),
    ]);

Future<void> _wait(WidgetTester t, bool Function() ready) async {
  for (var i = 0; i < 200; i++) {
    await t.pump(const Duration(milliseconds: 50));
    if (ready()) {
      await t.pumpAndSettle();
      return;
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
  }
  fail('Timed out waiting for the local import. Visible labels: '
      '${t.widgetList<Text>(find.byType(Text)).map((item) => item.data).toList()}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late _Sync sync;
  late _Shares shares;
  late WidgetRef shelf;
  late L10n l;
  late StreamSubscription<dynamic>? subscription;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud({
      'url': 'https://example.test',
      'libraryId': 'widget',
      'generation': 'original',
      'deviceId': 'device',
      'token': 'fixture'
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('anx-startup-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
  });
  tearDown(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  Future<void> mount(WidgetTester t,
      {bool smartDialog = false, NavigatorObserver? observer}) async {
    sync = _Sync();
    shares = _Shares();
    final original = ShareHandlerPlatform.instance;
    ShareHandlerPlatform.instance = shares;
    subscription = null;
    addTearDown(() async {
      ShareHandlerPlatform.instance = original;
      await subscription?.cancel();
      await shares.stream.close();
    });
    await t.pumpWidget(ProviderScope(
      overrides: [
        syncProvider.overrideWith(() => sync),
        bookListProvider.overrideWith(_Shelf.new),
      ],
      child: MaterialApp(
        navigatorKey: navigatorKey,
        navigatorObservers: [if (observer != null) observer],
        builder: smartDialog ? FlutterSmartDialog.init() : null,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Consumer(builder: (context, ref, _) {
          shelf = ref;
          l = L10n.of(context);
          return const Scaffold(body: Text('Shelf'));
        }),
      ),
    ));
    await t.pumpAndSettle();
    AnxToast.fToast.init(shelf.context);
  }

  void startAndroid() {
    subscription = startHomeServices(shelf, platform: AnxPlatformEnum.android);
  }

  Future<void> clearToast(WidgetTester t) async {
    AnxToast.fToast.removeQueuedCustomToasts();
    await t.pump(const Duration(seconds: 3));
    await t.pumpAndSettle();
  }

  testWidgets('Cold share imports once while sync is blocked, then fails',
      (t) async {
    await mount(t);
    final source = File('${root.path}/harbour.cbz');
    final page = img.encodePng(img.Image(width: 20, height: 30));
    final zip = Archive()..addFile(ArchiveFile.bytes('1.png', page));
    final bytes = ZipEncoder().encodeBytes(zip);
    source.writeAsBytesSync(bytes);
    startAndroid();
    sync.started.complete();
    shares.initial.complete(_media([source, source]));
    await t.pump();
    expect(sync.calls, [SyncDirection.both]);
    expect(shares.resets, 1);
    shares.stream.add(_media([source]));
    await _wait(
        t, () => find.text(l.importImportNBooks(1)).evaluate().isNotEmpty);
    expect(find.text('harbour.cbz'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
    await t.tap(find.text(l.importImportNBooks(1)));
    await _wait(t, () => sync.calls.contains(SyncDirection.upload));
    sync.finished.completeError(const SocketException('offline'));
    await clearToast(t);
    expect(sync.calls, [SyncDirection.both, SyncDirection.upload]);
    expect(find.byType(AlertDialog), findsNothing);
    final books = await t.runAsync(bookDao.selectNotDeleteBooks);
    expect(books!.single.title, 'harbour');
    expect(File(books.single.fileFullPath).readAsBytesSync(), bytes);
    expect(source.readAsBytesSync(), bytes);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'Stream first, late initial, same filename in two directories, then re-share',
      (t) async {
    await mount(t);
    final files = [
      for (final name in ['a', 'b'])
        File('${root.path}/$name/sample.epub')
          ..createSync(recursive: true)
          ..writeAsStringSync(name),
    ];
    startAndroid();
    shares.stream.add(_media(files));
    sync.started.completeError(StateError('init failed'));
    await _wait(
        t, () => find.text(l.importImportNBooks(2)).evaluate().isNotEmpty);
    expect(find.text('sample.epub'), findsNWidgets(2));
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    shares.initial.complete(_media(files.reversed.toList()));
    await t.pumpAndSettle();
    expect(shares.resets, 1);
    expect(sync.calls, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    shares.stream.add(_media(files));
    await _wait(
        t, () => find.text(l.importImportNBooks(2)).evaluate().isNotEmpty);
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(files.map((file) => file.readAsStringSync()), ['a', 'b']);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'A vanished attachment is marked missing and the next share is kept',
      (t) async {
    await mount(t);
    final missing = File('${root.path}/gone.epub');
    final first = File('${root.path}/first.epub')..writeAsStringSync('first');
    final second = File('${root.path}/second.epub')
      ..writeAsStringSync('second');
    startAndroid();
    shares.initial.complete(_media([first, missing]));
    await t.pump();
    shares.stream.add(_media([second]));
    await _wait(t, () => find.text(l.md5MissingFiles).evaluate().isNotEmpty);
    expect(find.text('gone.epub'), findsOneWidget);
    expect(find.text('first.epub'), findsOneWidget);
    expect(find.text(l.importImportNBooks(1)), findsOneWidget);
    expect(find.text('second.epub'), findsNothing);
    await t.tap(find.text(l.commonCancel));
    await _wait(t, () => find.text('second.epub').evaluate().isNotEmpty);
    expect(find.text('first.epub'), findsNothing);
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(first.readAsStringSync(), 'first');
    expect(second.readAsStringSync(), 'second');
    expect(t.takeException(), isNull);
  });

  testWidgets('Closing the shelf while startup is pending ignores late results',
      (t) async {
    await mount(t);
    startAndroid();
    unawaited(subscription!.cancel());
    subscription = null;
    await t.pumpWidget(const SizedBox.shrink());
    shares.initial.complete(_media([File('${root.path}/late.epub')]));
    sync.started.complete();
    await t.pumpAndSettle();
    expect(sync.calls, isEmpty);
    expect(shares.resets, 0);
    expect(shares.stream.hasListener, isFalse);
    expect(t.takeException(), isNull);
  });

  _WebViewEnvironment windowsEnvironment() {
    final windows = _WindowsPlatform();
    final previous = InAppWebViewPlatform.instance;
    final previousProfile = WindowsWebView.current;
    InAppWebViewPlatform.instance = windows;
    WindowsWebView.current = WindowsWebView();
    testTempDirOverride = root;
    addTearDown(() async {
      if (previous != null) InAppWebViewPlatform.instance = previous;
      testTempDirOverride = null;
      final current = WindowsWebView.current;
      if (current != null && current.active) await current.close();
      WindowsWebView.current = previousProfile;
    });
    return windows.environment;
  }

  testWidgets('Windows checks WebView2 before sync initialization completes',
      (t) async {
    await mount(t);
    final webview = windowsEnvironment();
    subscription = startHomeServices(shelf, platform: AnxPlatformEnum.windows);
    await t.pumpAndSettle();
    expect(webview.checks, 1);
    await _wait(t, () => webview.userDataFolder != null);
    await t.pumpAndSettle();
    expect(webview.userDataFolder,
        p.join(root.path, 'anx-cloud', LibraryWorkspace.scope!));
    expect(WindowsWebView.current!.ready?.platform, same(webview));
    expect(subscription, isNull);
    expect(shares.stream.hasListener, isFalse);
    sync.started.completeError(StateError('no network'));
    await t.pumpAndSettle();
    expect(webview.checks, 1);
    expect(t.takeException(), isNull);
  });

  testWidgets('Windows restarts use different profiles for A, B and local',
      (t) async {
    await mount(t);
    final webview = windowsEnvironment();
    final a = WindowsWebView.current!;
    await t.runAsync(() => a.ensureReady());
    final first = webview.userDataFolder;
    expect(first, p.join(root.path, 'anx-cloud', LibraryWorkspace.scope!));
    await LibraryWorkspace.scheduleCloud({
      'url': 'https://example.test',
      'libraryId': 'other',
      'generation': 'original',
      'deviceId': 'device',
      'token': 'fixture'
    });
    expect(a.ready, isNull);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    await expectLater(a.ensureReady(), throwsA(isA<WebView2Unavailable>()));
    await a.close();
    final b = WindowsWebView();
    WindowsWebView.current = b;
    await t.runAsync(() => b.ensureReady());
    expect(webview.userDataFolder, isNot(first));
    expect(webview.userDataFolder,
        p.join(root.path, 'anx-cloud', LibraryWorkspace.scope!));
    await LibraryWorkspace.scheduleLocal();
    await b.close();
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    final local = WindowsWebView();
    WindowsWebView.current = local;
    await t.runAsync(() => local.ensureReady());
    expect(webview.userDataFolder, root.path);
    expect(webview.checks, 3);
    expect(webview.disposed, 2);
  });

  testWidgets(
      'A hidden Windows reader detaches every view before closing its profile',
      (t) async {
    final webview = windowsEnvironment();
    final windows = WindowsWebView.current!;
    await t.pumpWidget(MaterialApp(
      navigatorKey: navigatorKey,
      home: Stack(children: [
        for (var i = 0; i < 2; i++)
          EpubWebView(
              url: 'about:blank',
              onWebViewCreated: (_) {},
              onRendererLost: () {}),
      ]),
    ));
    await _wait(t, () => webview.views.length == 2);
    final background = AnxHeadlessWebView(initialUrl: 'about:blank');
    final starting = background.run();
    await _wait(t, () => webview.views.length == 3);
    await starting;
    await t.pump();
    expect(find.byType(InAppWebView, skipOffstage: false), findsNWidgets(3));
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    try {
      expect(t.binding.framesEnabled, isFalse);
      final closing = windows.close();
      expect(windows.active, isFalse);
      expect(windows.ready, isNull);
      expect(webview.disposed, 0);
      expect(t.binding.hasScheduledFrame, isTrue);
      await t.pump();
      expect(find.byType(InAppWebView, skipOffstage: false), findsNothing);
      expect(webview.disposed, 0);
      await expectLater(
          windows.ensureReady(), throwsA(isA<WebView2Unavailable>()));
      final closingAgain = windows.close();
      final exited = webview.onBrowserProcessExited!;
      exited(BrowserProcessExitedDetail(kind: BrowserProcessExitKind.NORMAL));
      await t.pump();
      expect(closingAgain, same(closing));
      expect(webview.disposed, 1);
      await closing;
      expect(webview.onBrowserProcessExited, isNull);
      await background.dispose();
    } finally {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
      'Windows shutdown stays bounded if another app holds the browser profile',
      (t) async {
    final webview = windowsEnvironment();
    final windows = WindowsWebView.current!;
    await t.pumpWidget(LibraryWebView(
      builder: (environment) => const SizedBox.expand(),
    ));
    await _wait(t, () => windows.ready != null);
    final closing = windows.close();
    await t.pump();
    expect(webview.disposed, 0);
    await t.pump(const Duration(seconds: 3));
    await closing;
    expect(webview.disposed, 1);
    expect(webview.onBrowserProcessExited, isNull);
  });

  testWidgets(
      'A Windows shelf with no views closes without waiting for browser events',
      (t) async {
    final webview = windowsEnvironment();
    final windows = WindowsWebView.current!;
    await t.runAsync(() => windows.ensureReady());
    await windows.close();
    expect(webview.disposed, 1);
    expect(webview.onBrowserProcessExited, isNull);
  });

  testWidgets(
      'Closing Windows while a background import starts releases its late controller',
      (t) async {
    final webview = windowsEnvironment()..headlessStart = Completer<void>();
    final windows = WindowsWebView.current!;
    final background = AnxHeadlessWebView(initialUrl: 'about:blank');
    final starting = background.run();
    await _wait(t, () => webview.headless.isNotEmpty);
    final closing = windows.close();
    await t.pump();
    expect(webview.disposed, 0);
    webview.headlessStart!.complete();
    await t.pump();
    await starting;
    expect(webview.headlessStops, 1);
    expect(webview.disposed, 0);
    webview.onBrowserProcessExited!(
        BrowserProcessExitedDetail(kind: BrowserProcessExitKind.NORMAL));
    await t.pump();
    await closing;
    expect(webview.disposed, 1);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows unavailable profile folder never opens a default view',
      (t) async {
    await mount(t);
    final webview = windowsEnvironment();
    final blocked = File('${root.path}/blocked')..writeAsStringSync('file');
    testTempDirOverride = Directory(blocked.path);
    final windows = WindowsWebView.current!;
    startHomeServices(shelf, platform: AnxPlatformEnum.windows);
    await _wait(
        t, () => find.text(l.webview2StartFailed).evaluate().isNotEmpty);
    expect(webview.userDataFolder, isNull);
    expect(webview.views, isEmpty);
    expect(webview.headless, isEmpty);
    testTempDirOverride = root;
    await t.tap(find.text(l.commonRetry));
    await _wait(t, () => windows.ready != null);
    expect(webview.userDataFolder,
        p.join(root.path, 'anx-cloud', LibraryWorkspace.scope!));
  });

  testWidgets(
      'Windows cover restore offers retry without replacing the original',
      (t) async {
    await t.binding.setSurfaceSize(const Size(1000, 1000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await mount(t);
    final webview = windowsEnvironment()..installed = false;
    final book = Book.mock().copyWith(
        id: -1, filePath: 'file/story.epub', coverPath: 'cover/original.png');
    File(book.fileFullPath).writeAsStringSync('synthetic');
    final original = img.encodePng(img.Image(width: 20, height: 30));
    File(book.coverFullPath).writeAsBytesSync(original);
    book.id = (await t.runAsync(() => bookDao.save(book)))!;
    Navigator.of(shelf.context).push(MaterialPageRoute<void>(
      builder: (_) => BookDetail(book: book),
    ));
    // Keep pumping until the cover and optional background have decoded.
    // Once FakeAsync stops, unfinished reads can lock the file on Windows.
    final covers = find.byType(BookCover);
    final images = find.descendant(of: covers, matching: find.byType(RawImage));
    await _wait(t, () {
      final count = covers.evaluate().length;
      return shelf.read(bookTagEditorProvider(book.id)).hasValue &&
          shelf.read(bookDetailTimesProvider(book.id)).hasValue &&
          count > 0 &&
          t.widgetList<RawImage>(images).where((w) => w.image != null).length ==
              count;
    });
    await t.tap(find.byIcon(Icons.edit));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip(l.bookDetailRestoreOriginalCover));
    await t.pumpAndSettle();
    expect(find.text(l.webview2NotInstalled), findsOneWidget);
    expect(find.text(l.commonRetry), findsOneWidget);
    expect(webview.headless, isEmpty);
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    expect(book.coverPath, 'cover/original.png');
    expect(File(book.coverFullPath).readAsBytesSync(), original);
    await t.pumpWidget(const SizedBox.shrink());
    imageCache.clear();
    imageCache.clearLiveImages();
  });

  testWidgets(
      'Windows reader and import wait for one library profile, including overlay fallback',
      (t) async {
    await mount(t);
    final webview = windowsEnvironment()..creating = Completer<void>();
    final book = Book.mock().copyWith(id: -1, filePath: 'file/story.epub');
    book.id = (await t.runAsync(() => bookDao.save(book)))!;
    startHomeServices(shelf, platform: AnxPlatformEnum.windows);
    await _wait(t, () => webview.userDataFolder != null);
    final reading = pushToReadingPage(shelf, shelf.context, book);
    final failures = <int>[];
    final view = AnxHeadlessWebView(
      initialUrl: 'about:blank',
      onLoadError: (_, __, code, ___) => failures.add(code),
    );
    final importing = view.run();
    await t.pump();
    expect(webview.headless, isEmpty);
    expect(webview.views, isEmpty);
    expect(sync.downloads, isEmpty);
    webview.creating!.complete();
    await _wait(t, () => sync.downloads.isNotEmpty);
    await Future.wait([reading, importing]);
    expect(webview.checks, 1);
    expect(webview.headless, [webview]);
    expect(webview.headlessCallbacks.onRenderProcessGone, isNotNull);
    expect(webview.headlessCallbacks.onProcessFailed, isNotNull);
    expect(webview.views, isNotEmpty);
    expect(webview.views, everyElement(same(webview)));
    final params = t
        .widget<InAppWebView>(find.byType(InAppWebView, skipOffstage: false))
        .platform
        .params;
    final raw = _PageController();
    params.onProcessFailed!(
        raw, ProcessFailedDetail(kind: ProcessFailedKind.GPU_PROCESS_EXITED));
    expect(failures, isEmpty);
    params.onRenderProcessGone!(raw, RenderProcessGoneDetail(didCrash: true));
    params.onRenderProcessGone!(raw, RenderProcessGoneDetail(didCrash: false));
    await t.pump();
    expect(failures, [-1]);
    await view.dispose();
    await t.pump();
    expect(find.byType(InAppWebView, skipOffstage: false), findsNothing);
  });

  testWidgets(
      'Windows profile failure stops imports, then an in-place retry restores the reader',
      (t) async {
    await mount(t);
    final webview = windowsEnvironment()..creating = Completer<void>();
    final book = Book.mock().copyWith(id: -1, filePath: 'file/story.epub');
    book.id = (await t.runAsync(() => bookDao.save(book)))!;
    final reading = pushToReadingPage(shelf, shelf.context, book);
    await _wait(t, () => webview.userDataFolder != null);
    startHomeServices(shelf, platform: AnxPlatformEnum.windows);
    final source = File('${root.path}/story.epub')
      ..writeAsStringSync('synthetic');
    final failed = expectLater(
        getBookMetadata(source), throwsA(isA<WebView2Unavailable>()));
    webview.creating!.completeError(StateError('denied'));
    await t.pumpAndSettle();
    await failed;
    expect(webview.headless, isEmpty);
    expect(webview.views, isEmpty);
    expect(sync.downloads, isEmpty);
    expect(find.text(l.webview2StartFailed), findsOneWidget);
    expect(find.text(l.webview2Install), findsNothing);
    webview.creating = null;
    await t.tap(find.text(l.commonRetry));
    await _wait(t, () => sync.downloads.isNotEmpty);
    await reading;
    expect(webview.checks, 2);
    expect(WindowsWebView.current!.ready?.platform, same(webview));
    expect(sync.downloads.single.id, book.id);
  });

  testWidgets(
      'Windows translation, EPUB, visualization and search recover together',
      (t) async {
    await mount(t);
    final webview = windowsEnvironment()..installed = false;
    Navigator.of(shelf.context).push(MaterialPageRoute<void>(
      builder: (_) => Scaffold(
        body: Stack(children: [
          EpubWebView(
            url: 'about:blank',
            onWebViewCreated: (_) {},
            onRendererLost: () {},
          ),
          const VisualizationPage(
              title: 'Example', html: '<p>text</p>', sessionId: null),
          BingWebTranslateProvider().translate(
              'test', LangListEnum.english, LangListEnum.simplifiedChinese),
        ]),
      ),
    ));
    await t.pump(const Duration(milliseconds: 100));
    await t.pump(const Duration(milliseconds: 500));
    expect(webview.views, isEmpty);
    expect(find.text(l.commonRetry), findsNWidgets(3));
    webview.installed = true;
    await t.tap(find.text(l.commonRetry).last);
    for (var i = 0; i < 50 && webview.views.length < 3; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump();
    }
    expect(webview.checks, 2);
    expect(find.byType(InAppWebView), findsNWidgets(3));
    for (final view in t.widgetList<InAppWebView>(find.byType(InAppWebView))) {
      expect(view.platform.params.onRenderProcessGone, isNotNull);
      expect(view.platform.params.onProcessFailed, isNotNull);
    }
    openFullScreenSearch(shelf.context, 'book search');
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(SearchMenu), findsOneWidget);
    expect(find.byType(InAppWebView), findsOneWidget);
    final callbacks =
        t.widget<InAppWebView>(find.byType(InAppWebView)).platform.params;
    final raw = _PageController();
    for (final kind in [
      ProcessFailedKind.RENDER_PROCESS_UNRESPONSIVE,
      ProcessFailedKind.FRAME_RENDER_PROCESS_EXITED,
    ]) {
      callbacks.onProcessFailed!(raw, ProcessFailedDetail(kind: kind));
    }
    await t.pump();
    expect(find.byType(InAppWebView), findsOneWidget);
    callbacks.onProcessFailed!(raw,
        ProcessFailedDetail(kind: ProcessFailedKind.RENDER_PROCESS_EXITED));
    await t.pumpAndSettle();
    expect(find.byType(InAppWebView), findsNothing);
    expect(find.byType(WebViewInterrupted), findsOneWidget);
    await t.tap(find.text(L10n.of(shelf.context).commonRetry));
    await t.pumpAndSettle();
    expect(find.byType(InAppWebView), findsOneWidget);
    expect(webview.views, everyElement(same(webview)));
    expect(webview.checks, 2);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Windows switch blocks new views and retires a late profile',
      (t) async {
    await mount(t);
    final webview = windowsEnvironment()..creating = Completer<void>();
    startHomeServices(shelf, platform: AnxPlatformEnum.windows);
    await _wait(t, () => webview.userDataFolder != null);
    await LibraryWorkspace.scheduleLocal();
    webview.creating!.complete();
    await t.pumpAndSettle();
    expect(webview.disposed, 1);
    expect(WindowsWebView.current!.ready, isNull);
    await expectLater(AnxHeadlessWebView(initialUrl: 'about:blank').run(),
        throwsA(isA<WebView2Unavailable>()));
    expect(webview.checks, 1);
    expect(webview.views, isEmpty);
    expect(webview.headless, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('Windows timeout allows retry and discards the first result',
      (t) async {
    await mount(t);
    final late = Completer<void>();
    final webview = windowsEnvironment()..creating = late;
    startHomeServices(shelf, platform: AnxPlatformEnum.windows);
    await _wait(t, () => webview.userDataFolder != null);
    await t.pump(const Duration(seconds: 21));
    await t.pumpAndSettle();
    expect(find.text(l.webview2StartFailed), findsOneWidget);
    webview.creating = null;
    await t.tap(find.text(l.commonRetry));
    await _wait(t, () => WindowsWebView.current!.ready != null);
    final recovered = WindowsWebView.current!.ready;
    late.complete();
    await t.pumpAndSettle();
    expect(WindowsWebView.current!.ready, same(recovered));
    expect(webview.checks, 2);
    expect(webview.disposed, 1);
  });

  testWidgets('Missing WebView2 shows the install action during a slow sync',
      (t) async {
    await mount(t, smartDialog: true);
    final webview = windowsEnvironment()..installed = false;
    startHomeServices(shelf, platform: AnxPlatformEnum.windows);
    sync.started.complete();
    await t.pumpAndSettle();
    expect(sync.calls, [SyncDirection.both]);
    expect(webview.checks, 1);
    expect(WindowsWebView.current!.ready, isNull);
    expect(find.text(l.webview2NotInstalled), findsOneWidget);
    expect(find.text(l.webview2Install), findsOneWidget);
    sync.finished.complete();
    await t.tap(find.text(l.navBarBookshelf));
    await t.pumpAndSettle();
    expect(find.text('Shelf'), findsOneWidget);
    final book = Book.mock().copyWith(id: -1, filePath: 'file/story.epub');
    book.id = (await t.runAsync(() => bookDao.save(book)))!;
    unawaited(pushToReadingPage(shelf, shelf.context, book));
    await _wait(t, () => find.text(l.webview2Install).evaluate().isNotEmpty);
    expect(sync.downloads, isEmpty);
    expect(find.byType(EpubPlayer), findsNothing);
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  });

  testWidgets('reimport restores only the previewed EPUB and PDF originals',
      (t) async {
    await mount(t);
    final epub = File('${root.path}/renamed.EPUB');
    writeEpub(epub.path, '<p>Original edition</p>');
    final pdf = File('${root.path}/paper.pdf')
      ..writeAsBytesSync(buildThreePageTestPdf());
    final oldPdf = pdf.readAsBytesSync();
    final selected = [epub, pdf];
    final books = <Book>[];
    for (final file in selected) {
      final extension = file == epub ? 'epub' : 'pdf';
      final book = Book.mock().copyWith(
          id: -1,
          title: 'Edited title $extension',
          md5: await t.runAsync<String?>(() => MD5Service.calculateFileMd5(file.path)),
          filePath: 'file\\original.$extension',
          coverPath: 'cover/$extension.png',
          lastReadPosition: 'keep-position',
          readingPercentage: .61,
          groupId: 7,
          rating: 4.5);
      File(book.coverFullPath).writeAsStringSync('custom cover');
      book.id = (await t.runAsync(() => bookDao.save(book)))!;
      books.add(book);
    }
    final done = importBookList(selected, shelf.context, shelf);
    await _wait(t, () => find.text(l.importImportNBooks(2)).evaluate().isNotEmpty);
    expect(find.text(l.importDuplicateHint), findsNothing);
    pdf.writeAsBytesSync(buildThreePageTestPdf(secondPage: 'other edition'));
    await t.tap(find.text(l.importImportNBooks(2)));
    await _wait(t, () => find.text(l.importBatchResult(1, 1)).evaluate().isNotEmpty);
    expect(File(books.last.fileFullPath).existsSync(), isFalse);
    expect(File(books.first.fileFullPath).readAsBytesSync(), epub.readAsBytesSync());
    expect(find.text(l.bookCardChanged), findsOneWidget);
    pdf.writeAsBytesSync(oldPdf);
    await t.tap(find.text(l.importRetryFailed));
    await _wait(t, () => find.byType(AlertDialog).evaluate().isEmpty);
    await done;
    await clearToast(t);
    expect(File(books.last.fileFullPath).readAsBytesSync(), oldPdf);

    // Explicitly including a duplicate cannot replace the original or cover.
    final again = importBookList([pdf], shelf.context, shelf);
    await _wait(t, () => find.text(l.importDuplicateHint).evaluate().isNotEmpty);
    await t.tap(find.byType(Checkbox));
    await t.pumpAndSettle();
    await t.tap(find.text(l.importImportNBooks(1)));
    await _wait(t, () => find.byType(AlertDialog).evaluate().isEmpty);
    await again;
    await clearToast(t);
    for (final book in books) {
      final row = await t.runAsync(() => bookDao.selectBookById(book.id));
      expect(row!.toMap(), book.toMap());
      expect(File(book.coverFullPath).readAsStringSync(), 'custom cover');
    }
    expect(getFileDir().listSync(), hasLength(2));
    expect(await t.runAsync(bookDao.selectNotDeleteBooks), hasLength(2));
  });

  testWidgets('Mixed batch retries only failed files and keeps the raw sources',
      (t) async {
    await mount(t);
    Pdfrx.cacheDirectoryPath = root.path;
    final pdf = File('${root.path}/native.pdf')
      ..writeAsBytesSync(buildThreePageTestPdf());
    final source = File('${root.path}/first.cbz');
    final bad = File('${root.path}/failed.cbz')..writeAsStringSync('broken');
    final skip = File('${root.path}/no.xyz')..writeAsStringSync('unsupported');
    final duplicate = File('${root.path}/already.epub')
      ..writeAsStringSync('existing');
    List<int> comic(int width) {
      final image = img.encodePng(img.Image(width: width, height: 30));
      return ZipEncoder()
          .encodeBytes(Archive()..addFile(ArchiveFile.bytes('1.png', image)));
    }

    final original = comic(20);
    source.writeAsBytesSync(original);
    final existing = Book.mock().copyWith(
        id: -1,
        title: 'already on shelf',
        md5: await t.runAsync<String?>(
            () => MD5Service.calculateFileMd5(duplicate.path)),
        filePath: 'file/existing.epub');
    duplicate.copySync(existing.fileFullPath);
    await t.runAsync(() => bookDao.save(existing));
    windowsEnvironment().installed = false;
    final done = importBookList(
        [pdf, source, bad, skip, duplicate], shelf.context, shelf);
    await _wait(
        t, () => find.text(l.importImportNBooks(3)).evaluate().isNotEmpty);
    expect(find.text(l.importKindleLimit), findsOneWidget);
    expect(find.text(l.importDuplicateHint), findsOneWidget);
    expect(find.text(l.duplicateOf(existing.title)), findsOneWidget);
    await t.tap(find.text(l.importImportNBooks(3)));
    await _wait(
        t, () => find.text(l.importBatchResult(1, 2)).evaluate().isNotEmpty);
    expect(find.text(l.importRetryFailed), findsOneWidget);
    expect(find.text(l.importNBooksNotSupport(1)), findsOneWidget);
    expect(bad.readAsStringSync(), 'broken');
    // If a successful item were run again its changed bytes would add a row.
    final changed = comic(45);
    source.writeAsBytesSync(changed);
    final repaired = comic(31);
    bad.writeAsBytesSync(repaired);
    await t.tap(find.text(l.importRetryFailed));
    await _wait(
        t, () => find.text(l.importBatchResult(0, 3)).evaluate().isNotEmpty);
    expect(find.text(l.importRetryFailed), findsNothing);
    await t.tap(find.text(l.commonOk));
    await t.pumpAndSettle();
    await done;
    await clearToast(t);
    final books = await t.runAsync(bookDao.selectNotDeleteBooks);
    expect(books, hasLength(4));
    expect(
        File(books!.singleWhere((book) => book.isPdf).fileFullPath)
            .readAsBytesSync(),
        pdf.readAsBytesSync());
    final first = books.singleWhere((book) => book.title == 'first');
    final second = books.singleWhere((book) => book.title == 'failed');
    expect(File(first.fileFullPath).readAsBytesSync(), original);
    expect(File(second.fileFullPath).readAsBytesSync(), repaired);
    expect(second.md5,
        await t.runAsync<String?>(() => MD5Service.calculateFileMd5(bad.path)));
    expect(skip.readAsStringSync(), 'unsupported');
    expect(duplicate.readAsStringSync(), 'existing');
    expect(bad.readAsBytesSync(), repaired);
    expect(source.readAsBytesSync(), changed);
    expect(t.takeException(), isNull);
  });

  testWidgets('A late WebView2 environment is released after closing',
      (t) async {
    await mount(t);
    final webview = windowsEnvironment()..creating = Completer<void>();
    startHomeServices(shelf, platform: AnxPlatformEnum.windows);
    await t.pumpAndSettle();
    await _wait(t, () => webview.userDataFolder != null);
    await t.pumpAndSettle();
    expect(webview.userDataFolder,
        p.join(root.path, 'anx-cloud', LibraryWorkspace.scope!));
    await t.pumpWidget(const SizedBox.shrink());
    webview.creating!.complete();
    sync.started.complete();
    await t.pumpAndSettle();
    expect(WindowsWebView.current!.ready, isNull);
    expect(webview.disposed, 1);
    expect(sync.calls, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'Back during hashing dismisses only this import, preserving the original',
      (t) async {
    await mount(t);
    final file = File('${root.path}/back.epub')..writeAsStringSync('source');
    final closed = importBookList([file], shelf.context, shelf);
    navigatorKey.currentState!.pop();
    var complete = false;
    unawaited(closed.then((_) => complete = true));
    await _wait(t, () => complete);
    expect(find.text('Shelf'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(file.readAsStringSync(), 'source');
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'A deleted reader returns after the frame without creating a player or time row',
      (t) async {
    await mount(t);
    final deleted = Book.mock().copyWith(
      id: -1,
      filePath: 'file/deleted.epub',
      isDeleted: true,
      lastReadPosition: 'keep-me',
    );
    deleted.id = (await t.runAsync(() => bookDao.save(deleted)))!;
    final route = ReaderRoute<void>(
        cover: null,
        builder: (_) => ReadingPage(
            key: readingPageKey, book: deleted, initialThemes: const []));
    navigatorKey.currentState!.push(route);
    await t.pump();
    expect(find.byType(EpubPlayer), findsNothing);
    await t.pumpAndSettle();
    expect(find.text('Shelf'), findsOneWidget);
    expect(find.text(l.bookDeleted), findsOneWidget);
    expect(readingPageKey.currentState, isNull);
    await clearToast(t);
    final book = await t.runAsync(() => bookDao.selectBookById(deleted.id));
    expect(book!.isDeleted, isTrue);
    expect(book.lastReadPosition, 'keep-me');
    expect(await t.runAsync(readingTimeDao.selectAllReadingTime), isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('A deleted opening can exit before the toast overlay is ready',
      (t) async {
    await mount(t);
    AnxToast.fToast.context = null;
    navigatorKey.currentState!.push(ReaderRoute<void>(
        cover: null,
        builder: (_) => ReadingPage(
            book: Book.mock().copyWith(isDeleted: true),
            initialThemes: const [])));
    await t.pumpAndSettle();
    expect(find.text('Shelf'), findsOneWidget);
    expect(AnxToast.fToast.context, isNull);
    expect(find.byType(EpubPlayer), findsNothing);
    expect(await t.runAsync(readingTimeDao.selectAllReadingTime), isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('A route pushed during a deleted opening stays on top',
      (t) async {
    await mount(t);
    final navigator = navigatorKey.currentState!;
    navigator.push(ReaderRoute<void>(
        cover: null,
        builder: (_) => ReadingPage(
            book: Book.mock().copyWith(isDeleted: true),
            initialThemes: const [])));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      navigator.push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Next screen'))));
    });
    await t.pumpAndSettle();
    expect(find.text('Next screen'), findsOneWidget);
    navigator.pop();
    await t.pumpAndSettle();
    expect(find.text('Shelf'), findsOneWidget);
    expect(await t.runAsync(readingTimeDao.selectAllReadingTime), isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('Back while looking up an old link cancels the opening',
      (t) async {
    await mount(t);
    final book = Book.mock().copyWith(id: -1, filePath: 'file/wait.epub');
    book.id = (await t.runAsync(() => bookDao.save(book)))!;
    final navigator = navigatorKey.currentState!;
    navigator.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Previous search'))));
    await t.pumpAndSettle();
    final context = t.element(find.text('Previous search'));
    var done = false;
    unawaited(pushToReadingPage(shelf, context, book).then((_) => done = true));
    navigator.pop();
    expect(context.mounted, isTrue);
    await _wait(t, () => done);
    expect(sync.downloads, isEmpty);
    expect(shelf.read(currentReadingProvider).isReading, isFalse);
    expect(find.text('Shelf'), findsOneWidget);
    expect(await t.runAsync(readingTimeDao.selectAllReadingTime), isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'Download resumes the requested passage or the newest saved position once',
      (t) async {
    final observer = _ReaderObserver();
    await mount(t, observer: observer);
    final webview = windowsEnvironment();
    for (final passage in [true, false]) {
      final book = Book.mock().copyWith(
          id: -1,
          filePath: 'file/download-$passage.epub',
          md5: 'one',
          lastReadPosition: 'before');
      book.id = (await t.runAsync(() => bookDao.save(book)))!;
      sync.download = Completer<bool>();
      var done = false;
      final cfi = passage ? 'epubcfi(/6/12!/4/2/6)' : null;
      final target = passage ? 'Original text' : null;
      unawaited(pushToReadingPage(shelf, shelf.context, book,
              cfi: cfi, resumeAtCfi: passage, targetText: target)
          .then((_) => done = true));
      await _wait(t, () => sync.downloads.any((b) => b.id == book.id));
      expect(done, isFalse);
      expect(observer.opened, isEmpty);
      File(book.fileFullPath).createSync(recursive: true);
      await t.runAsync(
          () => bookDao.updateBook(book.copyWith(lastReadPosition: 'synced')));
      sync.download!.complete(true);
      await _wait(t, () => done);
      final reader = observer.opened.single;
      expect(reader.cfi, cfi);
      expect(reader.resumeAtCfi, passage);
      expect(reader.targetText, target);
      expect(reader.book.lastReadPosition, 'synced');
      expect(shelf.read(currentReadingProvider).isReading, isFalse);
      observer.opened.clear();
    }
    expect(sync.downloads, hasLength(2));
    expect(webview.checks, 1);
    expect(t.takeException(), isNull);
  });

  testWidgets('A late download never opens a changed file or covers a new page',
      (t) async {
    final observer = _ReaderObserver();
    await mount(t, observer: observer);
    final webview = windowsEnvironment();
    for (final kind in ['deleted', 'replaced', 'missing', 'navigated']) {
      final book =
          Book.mock().copyWith(id: -1, filePath: 'file/$kind.epub', md5: 'one');
      book.id = (await t.runAsync(() => bookDao.save(book)))!;
      sync.download = Completer<bool>();
      var done = false;
      unawaited(pushToReadingPage(shelf, shelf.context, book, cfi: 'old')
          .then((_) => done = true));
      await _wait(t, () => sync.downloads.any((b) => b.id == book.id));
      if (kind != 'missing') {
        File(book.fileFullPath).createSync(recursive: true);
      }
      if (kind == 'navigated') {
        navigatorKey.currentState!.push(MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Another screen'))));
        await t.pumpAndSettle();
      } else if (kind != 'missing') {
        await t.runAsync(() => bookDao.updateBook(book.copyWith(
            isDeleted: kind == 'deleted',
            md5: kind == 'replaced' ? 'two' : null)));
      }
      sync.download!.complete(true);
      await _wait(t, () => done);
      expect(observer.opened, isEmpty, reason: kind);
      expect(shelf.read(currentReadingProvider).isReading, isFalse);
      await clearToast(t);
    }
    expect(find.text('Another screen'), findsOneWidget);
    expect(await t.runAsync(readingTimeDao.selectAllReadingTime), isEmpty);
    expect(webview.checks, 1);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'Stale links never download a deleted, removed or replaced edition',
      (t) async {
    await mount(t);
    final webview = windowsEnvironment();
    for (final kind in ['deleted', 'removed', 'replaced', 'renamed', 'valid']) {
      final original = Book.mock().copyWith(
          id: -1,
          filePath: 'file/$kind.epub',
          md5: 'old',
          lastReadPosition: 'before');
      await t.runAsync(() async {
        original.id = await bookDao.save(original);
        if (kind == 'removed') {
          await bookDao
              .delete(BookDao.table, where: 'id = ?', whereArgs: [original.id]);
        } else {
          await bookDao.updateBook(original.copyWith(
            isDeleted: kind == 'deleted',
            md5: kind == 'replaced' ? 'new' : null,
            filePath: kind == 'renamed' ? 'file/other.epub' : null,
            lastReadPosition: 'current',
          ));
        }
      });
      var done = false;
      unawaited(pushToReadingPage(shelf, shelf.context, original)
          .then((_) => done = true));
      await _wait(t, () => done);
      if (kind != 'valid') {
        expect(sync.downloads, isEmpty, reason: kind);
        final changed = kind == 'replaced' || kind == 'renamed';
        expect(find.text(changed ? l.topicChanged : l.bookDeleted),
            findsOneWidget);
        await clearToast(t);
      }
      expect(shelf.read(currentReadingProvider).isReading, isFalse);
      expect(find.text('Shelf'), findsOneWidget);
    }
    expect(sync.downloads.single.lastReadPosition, 'current');
    expect(await t.runAsync(readingTimeDao.selectAllReadingTime), isEmpty);
    expect(webview.checks, 1);
    expect(t.takeException(), isNull);
  });
}
