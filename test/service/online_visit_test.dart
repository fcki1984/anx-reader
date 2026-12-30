import 'dart:async';
import 'dart:convert';
import 'dart:io' hide Cookie;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/network/certificate_trust.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/cloud/online_visit.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
// Exercise the pinned Dart adapters, mocking only their platform channels.
// ignore: depend_on_referenced_packages
import 'package:flutter_inappwebview_android/flutter_inappwebview_android.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_inappwebview_windows/flutter_inappwebview_windows.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _identity = {
  'deviceId': 'reader',
  'libraryId': 'books',
  'generation': 'initial',
  'expiresIn': 7200,
};
final _value = 'anx_web_${'v' * 43}';
final _cookie =
    'anx_session=$_value; Path=/; HttpOnly; SameSite=Strict; Max-Age=7200';
const _channel =
    MethodChannel('com.pichillilorenzo/flutter_inappwebview_cookiemanager');
const _profile = MethodChannel('com.anxcye.anx_reader/library');

class _Origin {
  String body = jsonEncode(_identity);
  List<String> cookies = [_cookie];
  int status = 200;
  final requests = <HttpRequest>[];
  late final CloudSyncClient client;
  Completer<void>? defer;
  final received = Completer<void>();

  Future<void> start({bool tls = false}) async {
    const dir = 'test/fixtures/certificate_trust';
    final server = tls
        ? await HttpServer.bindSecure(
            'localhost',
            0,
            SecurityContext()
              ..useCertificateChain('$dir/cert.pem')
              ..usePrivateKey('$dir/key.pem'))
        : await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      requests.add(req);
      if (!received.isCompleted) received.complete();
      if (defer != null) await defer!.future;
      req.response.statusCode = status;
      req.response.headers.contentType = ContentType.json;
      if (status == 302) req.response.headers.set('location', '/redirected');
      for (final header in cookies) {
        req.response.headers.add('set-cookie', header);
      }
      req.response.write(body);
      await req.response.close();
    });
    final url =
        '${tls ? "https://localhost" : "http://127.0.0.1"}:${server.port}';
    client = CloudSyncClient(
      baseUrl: url,
      token: 'synthetic-bearer',
      deviceId: 'reader',
      libraryId: 'books',
      generation: 'initial',
      useCertificateTrust: tls,
    );
    addTearDown(client.close);
  }
}

class _Environment extends Fake implements WindowsWebView {
  _Environment(this.ready);
  @override
  WebViewEnvironment? ready;
}

class _Store {
  _Store(this.client, {this.windows = false}) {
    if (windows) {
      WindowsInAppWebViewPlatform.registerWith();
    } else {
      AndroidInAppWebViewPlatform.registerWith();
    }
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_profile, (call) async {
      expect(call.method, 'isolatedWebViewScope');
      return scope;
    });
    messenger.setMockMethodCallHandler(_channel, (call) async {
      methods.add(call.method);
      final args = Map<String, dynamic>.from(call.arguments);
      expect(args['webViewEnvironmentId'], environment?.id);
      expect(args['url'], '${client.baseUrl}/api/auth/me');
      switch (call.method) {
        case 'setCookie':
          expect(args['name'], 'anx_session');
          expect(args['domain'], isNull);
          expect(args['path'], '/');
          expect(args['isHttpOnly'], isTrue);
          expect(args['sameSite'], 'Strict');
          expect(args['isSecure'], client.baseUrl.startsWith('https:'));
          expect(args['value'], isNot(client.token));
          expect(args['maxAge'], isNull);
          if (!started.isCompleted) started.complete();
          if (write != null) await write!.future;
          saved = {
            'name': args['name'],
            'value': args['value'],
            'domain': windows ? Uri.parse(client.baseUrl).host : null,
            'path': args['path'],
            'isHttpOnly': true,
            'isSecure': args['isSecure'],
            'sameSite': args['sameSite'],
            'isSessionOnly': windows ? false : null,
            'expiresDate': int.parse(args['expiresDate'].toString()) ~/
                (windows ? 1000 : 1),
          };
          return accept;
        case 'getCookies':
          return [
            {'name': 'other', 'value': 'unrelated'},
            if (saved != null && !hide) {...saved!, ...overrides},
            if (saved != null && duplicate) saved,
          ];
        case 'deleteCookie':
          expect(args['name'], 'anx_session');
          expect(args['path'], '/');
          expect(
              args['domain'], windows ? Uri.parse(client.baseUrl).host : null);
          if (!ignoreDelete) saved = null;
          return true;
        default:
          fail('Unexpected cookie operation ${call.method}');
      }
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(_channel, null);
      messenger.setMockMethodCallHandler(_profile, null);
      WindowsWebView.current = null;
    });
  }

  final CloudSyncClient client;
  final bool windows;
  bool nativeReady = true;
  String? scope = LibraryWorkspace.scope;
  WebViewEnvironment? environment;
  final methods = <String>[];
  final started = Completer<void>();
  Completer<void>? write;
  bool accept = true, hide = false, duplicate = false, ignoreDelete = false;
  Map<String, dynamic>? saved;
  Map<String, dynamic> overrides = {};
  final failures = <Object>[];
  bool active = true;
  DateTime now = DateTime.utc(2026, 12, 30, 2, 0, 0, 456);

  Future<void> useWindowsProfile(String path) async {
    const channel =
        MethodChannel('com.pichillilorenzo/flutter_webview_environment');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'create');
      expect(call.arguments['settings']['userDataFolder'], path);
      return true;
    });
    final env = await WebViewEnvironment.create(
        settings: WebViewEnvironmentSettings(userDataFolder: path));
    final control = MethodChannel('${channel.name}_${env.id}');
    messenger.setMockMethodCallHandler(control, (call) async {
      if (call.method == 'dispose') return null;
      expect(call.method, 'isInterfaceSupported');
      expect(call.arguments['interface'], 'ICoreWebView2Environment');
      return nativeReady;
    });
    environment = env;
    WindowsWebView.current = _Environment(env);
    addTearDown(() async {
      await env.dispose();
      messenger.setMockMethodCallHandler(control, null);
      messenger.setMockMethodCallHandler(channel, null);
    });
  }

  OnlineVisit visit() => OnlineVisit.forTesting(
        client,
        isCurrent: () => active,
        onFailure: failures.add,
        now: () => now,
        platform: windows ? AnxPlatformEnum.windows : AnxPlatformEnum.android,
        environment: environment,
      );
}

Future<_Store> _profileFor(_Origin origin, {bool windows = false}) async {
  if (!LibraryWorkspace.cloud) await LibraryWorkspace.startApplication();
  await LibraryWorkspace.scheduleCloud(origin.client.config);
  LibraryWorkspace.simulateRestart();
  await LibraryWorkspace.startApplication();
  await Prefs().initPrefs();
  expect(LibraryWorkspace.onlineLibrary, isTrue);
  final path = (await getAnxTempDir()).path;
  expect(path.replaceAll('\\', '/'),
      endsWith('/anx-online/${LibraryWorkspace.scope}'));
  final store = _Store(origin.client, windows: windows);
  if (windows) await store.useWindowsProfile(path);
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    LibraryWorkspace.simulateRestart();
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('online-visit-');
    testTempDirOverride = root;
    addTearDown(() async {
      testTempDirOverride = null;
      await root.delete(recursive: true);
    });
    Prefs().prefs = await SharedPreferences.getInstance();
    addTearDown(LibraryWorkspace.simulateRestart);
  });

  test('only a bound device can request a short, host-only native visit',
      () async {
    final origin = _Origin();
    await origin.start();
    final cookie = await origin.client.nativeVisit();
    expect(cookie.value, _value);
    expect(cookie.secure, isFalse);
    expect(cookie.expiresIn, 7200);
    expect(cookie.toString(), isNot(contains(_value)));
    final request = origin.requests.single;
    expect(request.method, 'POST');
    expect(request.uri.toString(), '/api/auth/native-visit');
    expect(request.headers.value('authorization'), 'Bearer synthetic-bearer');
    expect(request.headers.value('x-anx-device'), 'reader');
    expect(request.headers.value('x-anx-library'), 'books');
    expect(request.headers.value('x-anx-generation'), 'initial');
    expect(request.headers.value('cookie'), isNull);
    expect(request.headers.value('origin'), isNull);
    request.headers
        .forEach((name, _) => expect(name, isNot(startsWith('sec-fetch-'))));
    final other = CloudSyncClient(
      baseUrl: 'http://example.invalid',
      deviceId: 'reader',
      token: 'synthetic-bearer',
      libraryId: 'books',
      generation: 'initial',
      useCertificateTrust: false,
    );
    addTearDown(other.close);
    await expectLater(other.nativeVisit(), throwsFormatException);
    expect(other.requestCount, 0);
  });

  test(
      'rejects duplicate, widened, malformed and ambiguous cookies and redirects',
      () async {
    final origin = _Origin();
    await origin.start();
    for (final values in <List<String>>[
      [],
      [_cookie, _cookie],
      ['$_cookie; Domain=127.0.0.1'],
      ['$_cookie; HttpOnly'],
      [_cookie.replaceFirst('HttpOnly; ', '')],
      [_cookie.replaceFirst('Strict', 'Lax')],
      [_cookie.replaceFirst('7200', '120')],
      [_cookie.replaceFirst('Path=/', 'Path=/sub')],
      [_cookie.replaceFirst(_value, 'other')],
      ['$_cookie, other=foo'],
    ]) {
      origin.cookies = values;
      await expectLater(origin.client.nativeVisit(), throwsFormatException);
    }
    origin.cookies = [_cookie];
    origin.body = jsonEncode({..._identity, 'expiresIn': 60});
    await expectLater(origin.client.nativeVisit(), throwsFormatException);
    for (final key in ['deviceId', 'libraryId', 'generation']) {
      origin.body = jsonEncode({..._identity, key: 'other'});
      await expectLater(origin.client.nativeVisit(),
          throwsA(isA<CloudAuthRevokedException>()));
    }
    origin.status = 302;
    await expectLater(origin.client.nativeVisit(), throwsFormatException);
    expect(origin.requests.every((r) => r.uri.path == '/api/auth/native-visit'),
        isTrue);
  });

  test('TLS uses the selected service certificate and requires Secure',
      () async {
    final origin = _Origin();
    await origin.start(tls: true);
    final store = await _profileFor(origin, windows: true);
    final url = origin.client.baseUrl;
    await expectLater(origin.client.nativeVisit(), throwsA(anything));
    expect(origin.requests, isEmpty);
    final preview = await CertificateTrustService.preview(url);
    await CertificateTrustService.confirm(
        serviceId: 'anx-cloud', preview: preview);
    await expectLater(origin.client.nativeVisit(), throwsFormatException);
    origin.cookies = ['$_cookie; Secure'];
    final visit = store.visit();
    await visit.open();
    expect(visit.ready, isTrue);
    expect(store.saved?['isSecure'], isTrue);
    await visit.close();
  });

  for (final windows in [false, true]) {
    test(
        '${windows ? "Windows" : "Android"} uses the isolated profile, verifies readback and deletes only its cookie',
        () async {
      final origin = _Origin();
      await origin.start();
      final store = await _profileFor(origin, windows: windows);
      final visit = store.visit();
      expect(visit.ready, isFalse);
      final open = visit.open();
      expect(visit.open(), same(open));
      await open;
      expect(visit.ready, isTrue);
      expect(store.saved?['value'], _value);
      expect(origin.requests, hasLength(1));
      await visit.close();
      expect(visit.ready, isFalse);
      expect(store.saved, isNull);
      expect(store.methods,
          ['setCookie', 'getCookies', 'deleteCookie', 'getCookies']);
    });
  }

  test(
      'no default WebView profile for a missing Android suffix or stale WebView2 environment',
      () async {
    final origin = _Origin();
    await origin.start();
    final android = await _profileFor(origin);
    android.scope = null;
    await expectLater(android.visit().open(), throwsStateError);
    android.scope = 'other';
    await expectLater(android.visit().open(), throwsStateError);
    final windows = await _profileFor(origin, windows: true);
    final old = _Store(origin.client, windows: true);
    await old.useWindowsProfile(
        '${testTempDirOverride!.path}/anx-cloud/${LibraryWorkspace.scope}');
    await expectLater(old.visit().open(), throwsStateError);
    expect(old.methods, isEmpty);
    WindowsWebView.current = null;
    await expectLater(windows.visit().open(), throwsStateError);
    windows.environment = null;
    await expectLater(windows.visit().open(), throwsStateError);
    expect(origin.requests, isEmpty);
    expect(android.methods, isEmpty);
    expect(windows.methods, isEmpty);
  });

  test('a lost native environment cannot fall back to the default profile',
      () async {
    final origin = _Origin();
    await origin.start();
    final store = await _profileFor(origin, windows: true);
    store.nativeReady = false;
    await expectLater(store.visit().open(), throwsStateError);
    expect(origin.requests, isEmpty);
    store.nativeReady = true;
    origin.defer = Completer<void>();
    final visit = store.visit();
    final opening = visit.open();
    await origin.received.future;
    store.nativeReady = false;
    origin.defer!.complete();
    await expectLater(opening, throwsStateError);
    expect(store.methods, isEmpty);
    expect(visit.ready, isFalse);
  });

  test('cleanup never falls back to the default WebView2 profile', () async {
    final origin = _Origin();
    await origin.start();
    final store = await _profileFor(origin, windows: true);
    final visit = store.visit();
    await visit.open();
    store.nativeReady = false;
    await expectLater(visit.close(), throwsStateError);
    expect(store.methods, ['setCookie', 'getCookies']);
    expect(visit.ready, isFalse);
  });

  test('old Android without cookie metadata cannot open the page', () async {
    final origin = _Origin();
    await origin.start();
    final store = await _profileFor(origin);
    store.overrides = {
      'isSecure': null,
      'isHttpOnly': null,
      'sameSite': null,
      'path': null,
      'expiresDate': null,
    };
    final visit = store.visit();
    await expectLater(visit.open(), throwsStateError);
    expect(visit.ready, isFalse);
    expect(store.saved, isNull);
  });

  test('the native callback alone cannot confirm a login', () async {
    final origin = _Origin();
    await origin.start();
    final store = await _profileFor(origin, windows: true);
    for (final change in <Map<String, dynamic>>[
      {'value': 'wrong'},
      {'domain': '.127.0.0.1'},
      {'path': '/elsewhere'},
      {'isHttpOnly': null},
      {'isSecure': true},
      {'sameSite': 'None'},
      {'expiresDate': 1},
      {'isSessionOnly': true},
    ]) {
      store.overrides = change;
      final visit = store.visit();
      await expectLater(visit.open(), throwsStateError);
      expect(visit.ready, isFalse);
      expect(store.saved, isNull);
    }
    store.overrides = {};
    store.duplicate = true;
    await expectLater(store.visit().open(), throwsStateError);
    store.duplicate = false;
    store.hide = true;
    await expectLater(store.visit().open(), throwsStateError);
    store.hide = false;
    store.accept = false;
    await expectLater(store.visit().open(), throwsStateError);
    expect(store.saved, isNull);
  });

  test('only renew after three quarters of the visit, once, and fail closed',
      () async {
    final origin = _Origin();
    await origin.start();
    final store = await _profileFor(origin);
    final visit = store.visit();
    await visit.open();
    store.now = store.now.add(const Duration(minutes: 89, seconds: 59));
    await visit.renewIfDue();
    expect(origin.requests, hasLength(1));
    store.now = store.now.add(const Duration(seconds: 1));
    final renewing = visit.renewIfDue();
    expect(visit.renewIfDue(), same(renewing));
    await renewing;
    expect(origin.requests, hasLength(2));
    expect(visit.ready, isTrue);
    store.now = store.now.add(const Duration(minutes: 90));
    origin.status = 401;
    await expectLater(
        visit.renewIfDue(), throwsA(isA<CloudAuthRevokedException>()));
    expect(store.failures.single, isA<CloudAuthRevokedException>());
    expect(visit.ready, isFalse);
    expect(store.saved, isNull);
    expect(origin.requests, hasLength(3));
  });

  test('a late response from an old device is discarded before platform calls',
      () async {
    final origin = _Origin();
    await origin.start();
    final store = await _profileFor(origin);
    origin.defer = Completer<void>();
    final visit = store.visit();
    final opening = visit.open();
    await origin.received.future;
    store.active = false;
    origin.defer!.complete();
    await expectLater(opening, throwsStateError);
    expect(store.methods, isEmpty);
    expect(visit.ready, isFalse);
  });

  test(
      'a pending platform write drains before a new login and old cleanup cannot clear it',
      () async {
    final origin = _Origin();
    await origin.start();
    final store = await _profileFor(origin, windows: true);
    store.write = Completer<void>();
    final a = store.visit();
    final opening = a.open();
    await store.started.future;
    final b = store.visit();
    final next = b.open();
    store.write!.complete();
    await expectLater(opening, throwsStateError);
    await next;
    await a.close();
    expect(store.saved?['value'], _value);
    expect(a.ready, isFalse);
    expect(b.ready, isTrue);
    expect(store.methods, [
      'setCookie',
      'deleteCookie',
      'getCookies',
      'setCookie',
      'getCookies',
    ]);
    await b.close();
  });

  test('failure to clear a login is visible and never clears all cookies',
      () async {
    final origin = _Origin();
    await origin.start();
    final store = await _profileFor(origin);
    final visit = store.visit();
    await visit.open();
    store.ignoreDelete = true;
    await expectLater(visit.close(), throwsStateError);
    expect(visit.ready, isFalse);
    expect(store.methods, isNot(contains('deleteAllCookies')));
  });
}
