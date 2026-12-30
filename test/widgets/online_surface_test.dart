import 'dart:async';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/online/online_reader_controls.dart';
import 'package:anx_reader/page/online/online_surface.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:anx_reader/service/sync/cloud/online_visit.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

const _origin = 'https://cloud.example.test:8443';
const _path = '/read/book%2Fpart%201';
final _sha = 'a' * 64;
const _identity = {
  'libraryId': 'books',
  'generation': 'edition',
  'deviceId': 'test-device'
};
const _ready = {'type': 'ready', ..._identity};
const _bars = {
  'type': 'reader',
  'state': {
    'format': 'epub',
    'visible': true,
    'title': 'Synthetic book',
    'actions': ['search', 'toc'],
    'color': '#111111',
    'background': '#ffffff',
  },
};

class _Client extends CloudSyncClient {
  _Client()
      : super(
            baseUrl: _origin,
            token: 'synthetic-local-only',
            deviceId: _identity['deviceId']!,
            libraryId: _identity['libraryId']!,
            generation: _identity['generation']!,
            useCertificateTrust: false);
  @override
  Future<Map<String, dynamic>> me({CancelToken? cancelToken}) async =>
      {..._identity, 'latestSeq': 4};
}

class _Visit extends Fake implements OnlineVisit {
  _Visit(this.current, this.failure);
  final bool Function() current;
  final void Function(Object) failure;
  Completer<void>? gate;
  Object? openingError;
  Object? closingError;
  int closes = 0;
  bool opened = false;
  bool closed = false;
  @override
  bool get ready => current() && opened && !closed;
  @override
  Future<void> open() async {
    if (gate != null) await gate!.future;
    if (openingError != null) throw openingError!;
    opened = true;
  }

  @override
  Future<void> close() async {
    closed = true;
    closes++;
    if (closingError != null) throw closingError!;
  }
}

class _Platform extends InAppWebViewPlatform {
  final views = <PlatformInAppWebViewWidgetCreationParams>[];
  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
      PlatformInAppWebViewWidgetCreationParams params) {
    views.add(params);
    return _View(params);
  }
}

class _View extends PlatformInAppWebViewWidget {
  _View(super.params) : super.implementation();
  @override
  Widget build(BuildContext context) =>
      const SizedBox.expand(key: ValueKey('document'));
  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();
  @override
  void dispose() {}
}

class _Controller extends Fake implements InAppWebViewController {
  final scripts = <String>[];
  bool failCommand = false;
  late JavaScriptHandlerFunction handle;
  @override
  void addJavaScriptHandler(
      {required String handlerName, required Function callback}) {
    expect(handlerName, 'anxOnline');
    // Android and Windows use this exact runtime type to pass origin, URL
    // and frame identity along with the arguments.
    handle = callback as JavaScriptHandlerFunction;
  }

  @override
  Future<dynamic> evaluateJavascript(
      {required String source, ContentWorld? contentWorld}) async {
    scripts.add(source);
    if (failCommand) throw StateError('page closed');
  }

  Future<bool> send(Object? message,
      {String origin = _origin,
      String url = '$_origin$_path',
      bool main = true}) async {
    return await handle(
            _message(origin: origin, url: url, main: main, args: [message]))
        as bool;
  }
}

JavaScriptHandlerFunctionData _message(
        {String origin = _origin,
        String url = '$_origin$_path',
        bool main = true,
        List<dynamic> args = const []}) =>
    JavaScriptHandlerFunctionData(
        origin: WebUri(origin),
        requestUrl: WebUri(url),
        isMainFrame: main,
        args: args);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final server = onlinePageUri(_origin, _path, version: _sha);

  test(
      'constructs an encoded book URL with an optional exact edition and no credentials',
      () {
    expect(server.toString(), '$_origin$_path?anxClient=1&sha=$_sha');
    expect(server.pathSegments, ['read', 'book/part 1']);
    expect(server.userInfo, isEmpty);
    expect(
        onlinePageUri(_origin, '/notes').queryParameters, {'anxClient': '1'});
    final book = Uri.encodeComponent('合成 ?#%/1');
    expect(onlinePageUri(_origin, '/read/$book').pathSegments.last, '合成 ?#%/1');
    for (final base in [
      'file:///tmp',
      'https://user@library.test',
      'http://library.test#section',
      'https://library.test?query'
    ]) {
      expect(() => onlinePageUri(base, '/ai'), throwsArgumentError);
    }
    for (final path in [
      'relative',
      '//other.test',
      '/notes?anxClient=2',
      '/read/key#another'
    ]) {
      expect(() => onlinePageUri(_origin, path),
          throwsA(anyOf(isA<ArgumentError>(), isA<FormatException>())));
    }
  });

  test('recognizes the application routes and rejects non-page navigations',
      () {
    for (final path in [
      '/',
      '/ai',
      '/settings',
      '/statistics',
      '/notes',
      '/notes?book=test',
      '/read/a%2Fb',
      '/read/other?sha=$_sha'
    ]) {
      expect(onlineApplicationPage(server, Uri.parse('$_origin$path')), isTrue,
          reason: path);
    }
    for (final target in [
      null,
      '',
      '/notes',
      'file:///read/test',
      'about:blank',
      'https://cloud.example.test/ai',
      'http://cloud.example.test:8443/',
      'https://other.example.test:8443/notes',
      'https://me@cloud.example.test:8443/',
      '$_origin/api/books',
      '$_origin/read',
      '$_origin/read/',
      '$_origin/read/b/file',
      '$_origin/reader-frame.html'
    ]) {
      expect(
          onlineApplicationPage(
              server, target == null ? null : Uri.parse(target)),
          isFalse,
          reason: target);
    }
  });

  test('uses the pinned platform handler shape for main-document messages only',
      () {
    final parsed = JavaScriptHandlerFunctionData.fromMap({
      'origin': _origin,
      'requestUrl': server.toString(),
      'isMainFrame': true,
      'args': [_ready],
    });
    expect(onlineMessageSource(server, parsed!), isTrue);
    expect(onlineMessageSource(server, _message(main: false)), isFalse);
    expect(
        onlineMessageSource(
            server, _message(origin: 'https://cloud.example.test')),
        isFalse);
    expect(onlineMessageSource(server, _message(origin: 'null')), isFalse);
    expect(
        onlineMessageSource(
            server, _message(url: '$_origin/reader-frame.html')),
        isFalse);
    expect(
        onlineMessageSource(server, _message(url: 'https://elsewhere.test/ai')),
        isFalse);
    expect(
        onlineMessageSource(server, _message(url: '$_origin/ai?session=abc')),
        isTrue);
    final defaultPort = onlinePageUri('https://cloud.example.test', '/');
    expect(
        onlineMessageSource(
            defaultPort,
            _message(
                origin: 'https://cloud.example.test:443',
                url: 'https://cloud.example.test/settings')),
        isTrue);
  });

  late _Platform platform;
  late OnlineConnection connection;
  late GlobalKey<OnlineSurfaceState> key;
  late L10n t;
  late List<_Visit> visits;
  late int exits;
  late StateSetter redraw;

  Future<void> mount(WidgetTester tester,
      {void Function(_Visit visit)? configure}) async {
    final original = InAppWebViewPlatform.instance ?? _Platform();
    platform = _Platform();
    InAppWebViewPlatform.instance = platform;
    key = GlobalKey<OnlineSurfaceState>();
    visits = [];
    exits = 0;
    final client = _Client();
    connection = OnlineConnection(client, interval: Duration.zero);
    expect(await connection.connect(), isTrue);
    addTearDown(() {
      InAppWebViewPlatform.instance = original;
      connection.dispose();
      client.close();
    });
    await tester.runAsync(() => L10n.delegate.load(const Locale('en')));
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: StatefulBuilder(builder: (context, update) {
        redraw = update;
        t = L10n.of(context);
        return KeyedSubtree(
            key: ValueKey(connection.epoch),
            child: OnlineSurface(
              key: key,
              connection: connection,
              path: _path,
              version: _sha,
              visitFactory: (current, fail) {
                final visit = _Visit(current, fail);
                visits.add(visit);
                configure?.call(visit);
                return visit;
              },
              onClose: () => exits++,
            ));
      }),
    ));
    // Let deferred localizations and the asynchronous cookie setup finish.
    // The loading animation intentionally keeps scheduling frames until ready.
    for (var i = 0; i < 10 && visits.isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 25));
    }
    await tester.pump();
  }

  _Controller attach() {
    final controller = _Controller();
    platform.views.last.onWebViewCreated!(controller);
    return controller;
  }

  Future<_Controller> open(WidgetTester tester) async {
    await mount(tester);
    final controller = attach();
    expect(await controller.send(_ready), isTrue);
    await tester.pumpAndSettle();
    return controller;
  }

  testWidgets('a pending native visit cannot mount a document after Back',
      (tester) async {
    final held = Completer<void>();
    await mount(tester, configure: (visit) => visit.gate = held);
    expect(platform.views, isEmpty);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(exits, 1);
    expect(visits.single.current(), isFalse);
    held.complete();
    await tester.pump();
    expect(platform.views, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(visits.single.closed, isTrue);
  });

  testWidgets(
      'configures a single document and preserves child navigation while checking its main route',
      (tester) async {
    await mount(tester);
    final view = platform.views.single;
    final controller = attach();
    expect(view.initialUrlRequest!.url!.toString(), server.toString());
    expect(view.initialUrlRequest!.headers, isNull);
    final settings = view.initialSettings!;
    expect(settings.useShouldOverrideUrlLoading, isTrue);
    expect(settings.javaScriptBridgeForMainFrameOnly, isTrue);
    expect(settings.javaScriptHandlersForMainFrameOnly, isTrue);
    expect(settings.pluginScriptsForMainFrameOnly, isTrue);
    expect(settings.allowFileAccess, isFalse);
    expect(settings.allowContentAccess, isFalse);
    expect(settings.allowFileAccessFromFileURLs, isFalse);
    expect(settings.allowUniversalAccessFromFileURLs, isFalse);
    expect(settings.supportMultipleWindows, isFalse);
    expect(settings.javaScriptCanOpenWindowsAutomatically, isFalse);
    expect(settings.thirdPartyCookiesEnabled, isFalse);
    Future<NavigationActionPolicy?> navigate(String url,
            {bool main = true}) async =>
        view.shouldOverrideUrlLoading!(
            controller,
            NavigationAction(
                request: URLRequest(url: WebUri(url)), isForMainFrame: main));
    expect(await navigate('$_origin/ai'), NavigationActionPolicy.ALLOW);
    expect(await navigate('$_origin/reader-frame.html', main: false),
        NavigationActionPolicy.ALLOW);
    expect(await navigate('$_origin/reader-frame.html'),
        NavigationActionPolicy.CANCEL);
    expect(await navigate('https://elsewhere.example.test/'),
        NavigationActionPolicy.CANCEL);
    expect(await navigate('$_origin/api/books'), NavigationActionPolicy.CANCEL);
    await key.currentState!.release();
    expect(await navigate('$_origin/notes'), NavigationActionPolicy.CANCEL);
  });

  testWidgets(
      'a matching ready message reveals the page and only current reader commands reach it',
      (tester) async {
    await mount(tester);
    final controller = attach();
    expect(await controller.send(_bars), isFalse);
    expect(await controller.send({'type': 'close'}), isFalse);
    expect(await controller.send(_ready, main: false), isFalse);
    expect(
        await controller.send(_ready, origin: 'https://other.test'), isFalse);
    expect(await controller.send(_ready, url: '$_origin/reader-frame.html'),
        isFalse);
    expect(await controller.send('unsupported'), isFalse);
    expect(await controller.handle(_message(args: [_ready, _ready])), isFalse);
    expect(await controller.send(_ready), isTrue);
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(
        await controller.send({
          'type': 'reader',
          'state': {'format': 'other'}
        }),
        isFalse);
    expect(await controller.send(_bars), isTrue);
    await tester.pumpAndSettle();
    expect(find.byType(OnlineReaderControls), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('search')));
    await tester.pump();
    expect(controller.scripts, ['window.__anxOnline?.action("search",null)']);
    expect(await controller.send({'type': 'reader', 'state': null}), isTrue);
    await tester.pump();
    expect(find.byType(OnlineReaderControls), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(controller.scripts.last, 'window.__anxOnline?.back()');
    expect(exits, 0);
    expect(await controller.send({'type': 'close'}), isTrue);
    expect(await controller.send({'type': 'close'}), isFalse);
    expect(exits, 1);
  });

  for (final field in _identity.keys) {
    testWidgets('a different $field never reveals the application document',
        (tester) async {
      await mount(tester);
      final controller = attach();
      expect(await controller.send({..._ready, field: 'other'}), isFalse);
      expect(connection.state, OnlineConnectionState.revoked);
      expect(await controller.send(_ready), isFalse);
      expect(await controller.send(_bars), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(visits.single.closed, isTrue);
    });
  }

  for (final type in ['offline', 'changed', 'revoked']) {
    testWidgets('$type invalidates old callbacks even before a new frame',
        (tester) async {
      final controller = await open(tester);
      expect(await controller.send({'type': type}), isTrue);
      expect(
          connection.state,
          type == 'offline'
              ? OnlineConnectionState.offline
              : OnlineConnectionState.revoked);
      if (type == 'offline') expect(await connection.connect(), isTrue);
      expect(await controller.send(_bars), isFalse);
      expect(await controller.send({'type': 'close'}), isFalse);
      expect(exits, 0);
    });
  }

  testWidgets(
      'simultaneous checkpoints wait for one response and release unblocks the next request',
      (tester) async {
    final controller = await open(tester);
    final first = key.currentState!.checkpoint();
    final second = key.currentState!.checkpoint();
    expect(controller.scripts, ['window.__anxOnline?.checkpoint(1)']);
    expect(
        await controller
            .send({'type': 'flushed', 'id': 1, 'ok': true}, main: false),
        isFalse);
    expect(await controller.send({'type': 'flushed', 'id': 1, 'ok': true}),
        isTrue);
    expect(await first, isTrue);
    expect(await second, isTrue);
    final failed = key.currentState!.checkpoint();
    expect(await controller.send({'type': 'flushed', 'id': 2, 'ok': false}),
        isTrue);
    expect(await failed, isFalse);
    final leaving = key.currentState!.checkpoint();
    await key.currentState!.release();
    expect(await leaving, isFalse);
    expect(await controller.send({'type': 'flushed', 'id': 3, 'ok': true}),
        isFalse);
    expect(visits.single.closed, isTrue);
  });

  testWidgets(
      'both callers finish on a checkpoint timeout and a later attempt can succeed',
      (tester) async {
    final controller = await open(tester);
    final result = <bool>[];
    unawaited(key.currentState!.checkpoint().then(result.add));
    unawaited(key.currentState!.checkpoint().then(result.add));
    await tester.pump(const Duration(seconds: 30));
    expect(result, [false, false]);
    final retry = key.currentState!.checkpoint();
    expect(controller.scripts.last, 'window.__anxOnline?.checkpoint(2)');
    expect(await controller.send({'type': 'flushed', 'id': 1, 'ok': true}),
        isFalse);
    expect(await controller.send({'type': 'flushed', 'ok': true}), isFalse);
    expect(await controller.send({'type': 'flushed', 'id': 2, 'ok': false}),
        isTrue);
    expect(await retry, isFalse);
    final third = key.currentState!.checkpoint();
    expect(await controller.send({'type': 'flushed', 'id': 3, 'ok': true}),
        isTrue);
    expect(await third, isTrue);
  });

  testWidgets(
      'a document that never becomes ready can retry and ignores the retired page',
      (tester) async {
    await mount(tester);
    final old = attach();
    await tester.pump(const Duration(seconds: 26));
    await tester.pumpAndSettle();
    expect(visits.single.closed, isTrue);
    expect(find.text(t.onlineWebViewFailed), findsOneWidget);
    expect(find.byType(InAppWebView), findsNothing);
    await tester.tap(find.text(t.commonRetry));
    await tester.pump();
    await tester.pump();
    expect(visits, hasLength(2));
    expect(await old.send(_ready), isFalse);
    final fresh = attach();
    expect(await fresh.send(_ready), isTrue);
    await tester.pumpAndSettle();
    expect(find.text(t.onlineWebViewFailed), findsNothing);
    expect(await old.send({'type': 'close'}), isFalse);
    expect(exits, 0);
    expect(await fresh.send(_bars), isTrue);
  });

  testWidgets('only a current main-document failure retires an open page',
      (tester) async {
    final controller = await open(tester);
    final view = platform.views.last;
    WebResourceRequest request(bool main) =>
        WebResourceRequest(url: WebUri.uri(server), isForMainFrame: main);
    final response = WebResourceResponse(
        statusCode: 502, reasonPhrase: 'Synthetic', headers: {});
    view.onReceivedHttpError!(controller, request(false), response);
    view.onReceivedError!(
        controller,
        request(true),
        WebResourceError(
            description: 'Canceled navigation',
            type: WebResourceErrorType.CANCELLED));
    await tester.pump();
    expect(visits.single.closed, isFalse);
    expect(find.byType(InAppWebView), findsOneWidget);
    final pending = key.currentState!.checkpoint();
    view.onReceivedHttpError!(controller, request(true), response);
    await tester.pumpAndSettle();
    expect(await pending, isFalse);
    expect(visits.single.closed, isTrue);
    expect(find.text(t.onlineWebViewFailed), findsOneWidget);
    expect(await controller.send(_ready), isFalse);
    await tester.tap(find.byTooltip(t.onlineBackToShelf));
    expect(exits, 1);
  });

  testWidgets(
      'only the current ready main document can ask the OS to open a web link',
      (tester) async {
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    final launches = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    var accepted = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'canLaunch') return true;
      launches.add(call);
      return accepted;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await mount(tester);
    final controller = attach();
    const url = 'https://links.example.test/article?q=x#figure';
    const link = {'type': 'external', 'url': url};
    expect(await controller.send(link), isFalse);
    expect(await controller.send(_ready), isTrue);
    await tester.pumpAndSettle();
    expect(await controller.send(link, main: false), isFalse);
    expect(
        await controller.send(link, origin: 'https://elsewhere.test'), isFalse);
    expect(await controller.send(link, url: '$_origin/reader-frame.html'),
        isFalse);
    for (final invalid in [
      null,
      2,
      '',
      '/read/book',
      'about:blank',
      'file:///local',
      'mailto:test@example.test',
      'https://user@links.example.test/',
      'http:/missing-host',
      'https://links.example.test/${'x' * 8192}',
    ]) {
      expect(
          await controller.send({'type': 'external', 'url': invalid}), isFalse,
          reason: invalid.toString());
    }
    expect(launches, isEmpty);
    expect(await controller.send(link), isTrue);
    expect(launches.single.method, 'launch');
    expect(launches.single.arguments['url'], url);
    expect(launches.single.arguments['useWebView'], isFalse);
    expect(launches.single.arguments['headers'], isEmpty);
    expect(
        await controller
            .send({'type': 'external', 'url': 'http://links.example.test/'}),
        isTrue);
    accepted = false;
    expect(await controller.send(link), isFalse);
    expect(launches, hasLength(3));
    expect(exits, 0);
    expect(visits.single.ready, isTrue);
    await key.currentState!.release();
    expect(await controller.send(link), isFalse);
    expect(launches, hasLength(3));
  });

  testWidgets('only a ready, current visit delegates file picking to Android',
      (tester) async {
    await mount(tester);
    final controller = attach();
    final view = platform.views.single;
    final request = ShowFileChooserRequest(
        acceptTypes: const ['image/*'],
        isCaptureEnabled: false,
        mode: ShowFileChooserRequestMode.OPEN_MULTIPLE);
    Future<ShowFileChooserResponse> choose() async =>
        (await view.onShowFileChooser!(controller, request))!;
    final state = key.currentState!;
    final early = await choose();
    expect(early.handledByClient, isTrue);
    expect(early.filePaths, isNull);
    expect(state.picking, isFalse);
    expect(await controller.send(_ready), isTrue);
    await tester.pumpAndSettle();
    expect((await choose()).handledByClient, isFalse);
    expect(state.picking, isTrue);
    state.returnedFromPicker();
    expect(state.picking, isFalse);
    connection.disconnect();
    expect(await connection.connect(), isTrue);
    final retired = await choose();
    expect(retired.handledByClient, isTrue);
    expect(retired.filePaths, isNull);
    expect(state.picking, isFalse);
  });

  testWidgets('a failed visit can retry and ignores its old failure listener',
      (tester) async {
    await mount(tester, configure: (visit) {
      if (visits.length == 1) visit.openingError = StateError('failed setup');
    });
    await tester.pumpAndSettle();
    expect(platform.views, isEmpty);
    final first = visits.single;
    expect(first.closed, isTrue);
    expect(find.text(t.onlineWebViewFailed), findsOneWidget);
    await tester.tap(find.text(t.commonRetry));
    await tester.pump();
    await tester.pump();
    expect(visits, hasLength(2));
    final controller = attach();
    expect(await controller.send(_ready), isTrue);
    first.failure(const CloudAuthRevokedException());
    await tester.pumpAndSettle();
    expect(connection.online, isTrue);
    expect(visits.last.closed, isFalse);
    expect(find.text(t.onlineWebViewFailed), findsNothing);
    expect(await controller.send(_bars), isTrue);
  });

  testWidgets('a failed script finishes the save check and offers retry',
      (tester) async {
    final controller = await open(tester);
    controller.failCommand = true;
    final pending = key.currentState!.checkpoint();
    await tester.pumpAndSettle();
    expect(await pending, isFalse);
    expect(visits.single.closed, isTrue);
    expect(find.text(t.onlineWebViewFailed), findsOneWidget);
    expect(await controller.send(_ready), isFalse);
    expect(connection.online, isTrue);
  });

  testWidgets(
      'cleanup is shared and a local cleanup error cannot reopen a page',
      (tester) async {
    final controller = await open(tester);
    visits.single.closingError = StateError('synthetic cleanup failure');
    final state = key.currentState!;
    final first = state.release();
    final second = state.release();
    expect(identical(first, second), isTrue);
    await Future.wait([first, second]);
    expect(await controller.send(_bars), isFalse);
    expect(await controller.send({'type': 'close'}), isFalse);
    expect(exits, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(visits.single.closes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'a lost renderer ends the document and a retired crash cannot dismiss its replacement',
      (tester) async {
    final controller = await open(tester);
    final view = platform.views.last;
    void crash() => view.onRenderProcessGone!(
        controller, RenderProcessGoneDetail(didCrash: true));
    crash();
    await tester.pumpAndSettle();
    expect(find.text(t.onlineWebViewFailed), findsOneWidget);
    expect(visits.single.closed, isTrue);
    await tester.tap(find.text(t.commonRetry));
    await tester.pump();
    await tester.pump();
    final current = attach();
    expect(await current.send(_ready), isTrue);
    crash();
    await tester.pumpAndSettle();
    expect(visits.last.ready, isTrue);
    expect(find.text(t.onlineWebViewFailed), findsNothing);
  });

  testWidgets(
      'a same-frame reconnect retires the pending save and mounts an independent document',
      (tester) async {
    final old = await open(tester);
    final oldVisit = visits.single;
    final pending = key.currentState!.checkpoint();
    connection.disconnect();
    expect(await connection.connect(), isTrue);
    // Flutter may coalesce offline and online into one frame. Match the
    // library host's visit boundary even if no offline frame was rendered.
    redraw(() => key = GlobalKey<OnlineSurfaceState>());
    await tester.pump();
    await tester.pump();
    expect(visits, hasLength(2));
    expect(oldVisit.closed, isTrue);
    expect(await pending, isFalse);
    final fresh = attach();
    expect(await fresh.send(_ready), isTrue);
    final save = key.currentState!.checkpoint();
    expect(await old.send({'type': 'flushed', 'id': 1, 'ok': true}), isFalse);
    expect(await fresh.send({'type': 'flushed', 'id': 1, 'ok': false}), isTrue);
    expect(await save, isFalse);
    expect(await old.send({'type': 'close'}), isFalse);
    expect(exits, 0);
    expect(visits.last.ready, isTrue);
  });

  testWidgets('an invalidated native visit never executes an old UI callback',
      (tester) async {
    final controller = await open(tester);
    expect(await controller.send(_bars), isTrue);
    await tester.pumpAndSettle();
    final controls =
        tester.widget<OnlineReaderControls>(find.byType(OnlineReaderControls));
    connection.disconnect();
    expect(await connection.connect(), isTrue);
    controls.onAction('seek', 0.42);
    await tester.pump();
    expect(controller.scripts, isEmpty);
    expect(await controller.send({'type': 'close'}), isFalse);
    expect(exits, 0);
  });
}
