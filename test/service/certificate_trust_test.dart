import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/network/certificate_trust.dart';
import 'package:anx_reader/service/network/http_proxy_overrides.dart';
import 'package:anx_reader/service/sync/webdav_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RealHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory fixtureDir;
  late SharedPreferences preferences;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();
    Prefs().prefs = preferences;
    fixtureDir = Directory('test/fixtures/certificate_trust');
  });

  Future<({HttpServer server, List<int> requests})> startServer(
      String cert, String key) async {
    final context = SecurityContext()
      ..useCertificateChain('${fixtureDir.path}/$cert')
      ..usePrivateKey('${fixtureDir.path}/$key');
    final requests = <int>[0];
    final server = await HttpServer.bindSecure('localhost', 0, context);
    server.listen((request) {
      requests[0]++;
      request.response.close();
    });
    return (server: server, requests: requests);
  }

  test('preview performs TLS only and trust is scoped to service and port',
      () async {
    await HttpOverrides.runZoned(() async {
      final first = await startServer('cert.pem', 'key.pem');
      final second = await startServer('other_cert.pem', 'other_key.pem');
      addTearDown(first.server.close);
      addTearDown(second.server.close);
      final url = 'https://localhost:${first.server.port}/dav';

      final preview = await CertificateTrustService.preview(url);
      expect(preview.host, 'localhost');
      expect(preview.port, first.server.port);
      expect(preview.sha256, matches(RegExp(r'^[a-f0-9]{64}$')));
      expect(first.requests.single, 0, reason: 'preview sends no HTTP request');

      await preferences.setBool('trustUserCertificates', true);
      final strictClient = AnxHttpProxyOverrides().createHttpClient(null);
      await expectLater(
        strictClient.getUrl(Uri.parse(url)).then((request) => request.close()),
        throwsA(anything),
        reason: 'the legacy global switch cannot authorize a certificate',
      );
      strictClient.close(force: true);
      expect(first.requests.single, 0);

      final isolatedClient = HttpClient()
        ..badCertificateCallback = CertificateTrustService.callback('webdav');
      await expectLater(
        isolatedClient
            .getUrl(Uri.parse(url))
            .then((request) => request.close()),
        throwsA(anything),
        reason: 'an unconfirmed certificate must be rejected',
      );
      isolatedClient.close(force: true);
      expect(first.requests.single, 0);

      await CertificateTrustService.confirm(
          serviceId: 'webdav', preview: preview);
      final webdavClient = HttpClient()
        ..badCertificateCallback = CertificateTrustService.callback('webdav');
      final response =
          await (await webdavClient.getUrl(Uri.parse(url))).close();
      await response.drain<void>();
      webdavClient.close(force: true);
      expect(first.requests.single, 1);
      final isolatedServiceClient = HttpClient()
        ..badCertificateCallback =
            CertificateTrustService.callback('ai-provider:example');
      await expectLater(
        isolatedServiceClient
            .getUrl(Uri.parse(url))
            .then((request) => request.close()),
        throwsA(anything),
      );
      isolatedServiceClient.close(force: true);
      expect(first.requests.single, 1);
      final socket = await SecureSocket.connect(
        'localhost',
        first.server.port,
        onBadCertificate: (_) => true,
      );
      final cert = socket.peerCertificate!;
      await socket.close();
      expect(
          CertificateTrustService.allows(
              'webdav', cert, 'localhost', first.server.port),
          isTrue);
      expect(
          CertificateTrustService.allows(
              'tavily-search', cert, 'localhost', first.server.port),
          isFalse);
      expect(
          CertificateTrustService.allows(
              'webdav', cert, 'localhost', first.server.port + 1),
          isFalse);

      final changed = await CertificateTrustService.preview(
          'https://localhost:${second.server.port}/dav');
      await CertificateTrustService.confirm(
          serviceId: 'webdav', preview: changed);
      final changedSocket = await SecureSocket.connect(
        'localhost',
        second.server.port,
        onBadCertificate: (_) => true,
      );
      final changedCert = changedSocket.peerCertificate!;
      await changedSocket.close();
      expect(
          CertificateTrustService.allows(
              'webdav', changedCert, 'localhost', second.server.port),
          isTrue);
      expect(
          CertificateTrustService.allows(
              'webdav', cert, 'localhost', second.server.port),
          isFalse);
      expect(CertificateTrustService.entries, hasLength(2));

      await CertificateTrustService.revoke(serviceId: 'webdav', httpsUrl: url);
      expect(CertificateTrustService.entries, hasLength(1));
      expect(
          CertificateTrustService.allows(
              'webdav', cert, 'localhost', first.server.port),
          isFalse);
      expect(preferences.getString(CertificateTrustService.preferenceKey),
          isNotNull);
    },
        createHttpClient: (context) =>
            _RealHttpOverrides().createHttpClient(context));
  });

  test('rejects non HTTPS URL and malformed preview', () async {
    expect(() => CertificateTrustService.preview('http://localhost'),
        throwsFormatException);
    expect(
        () => CertificateTrustService.confirm(
              serviceId: 'webdav',
              preview: const CertificatePreview(
                url: 'https://localhost',
                host: 'different.local',
                port: 443,
                sha256: 'x',
              ),
            ),
        throwsFormatException);
    expect(
        jsonDecode(
            preferences.getString(CertificateTrustService.preferenceKey) ??
                '{}'),
        isEmpty);
  });

  test('malformed local entries never become trust', () async {
    await preferences.setString(
      CertificateTrustService.preferenceKey,
      '{"webdav":{"localhost:443":true,"localhost:8443":"bad"},'
      '"broken":false}',
    );
    expect(CertificateTrustService.entries, isEmpty);
  });

  test(
      'WebDAV readBytes rejects an untrusted HTTPS redirect and revoke closes clients',
      () async {
    await HttpOverrides.runZoned(() async {
      final aContext = SecurityContext()
        ..useCertificateChain('${fixtureDir.path}/cert.pem')
        ..usePrivateKey('${fixtureDir.path}/key.pem');
      final bContext = SecurityContext()
        ..useCertificateChain('${fixtureDir.path}/other_cert.pem')
        ..usePrivateKey('${fixtureDir.path}/other_key.pem');
      var aRequests = 0;
      var bRequests = 0;
      final authorizationsAtA = <String?>[];
      String? authorizationAtB;
      final a = await HttpServer.bindSecure('localhost', 0, aContext);
      final b = await HttpServer.bindSecure('localhost', 0, bContext);
      addTearDown(a.close);
      addTearDown(b.close);
      b.listen((request) {
        bRequests++;
        authorizationAtB =
            request.headers.value(HttpHeaders.authorizationHeader);
        request.response.write('unexpected private response');
        request.response.close();
      });
      a.listen((request) {
        aRequests++;
        final authorization =
            request.headers.value(HttpHeaders.authorizationHeader);
        authorizationsAtA.add(authorization);
        if (authorization == null) {
          request.response
            ..statusCode = HttpStatus.unauthorized
            ..headers.set(
                HttpHeaders.wwwAuthenticateHeader, 'Basic realm="fixture"');
        } else {
          request.response
            ..statusCode = HttpStatus.found
            ..headers.set(HttpHeaders.locationHeader,
                'https://localhost:${b.port}/redirected-book');
        }
        request.response.close();
      });

      final aUrl = 'https://localhost:${a.port}/dav';
      final preview = await CertificateTrustService.preview(aUrl);
      await CertificateTrustService.confirm(
          serviceId: 'webdav', preview: preview);
      final webdav = WebdavClient(
        url: aUrl,
        username: 'fixture-user',
        password: 'fixture-password',
      );
      await expectLater(webdav.readBytes('book.epub'), throwsA(anything));
      expect(aRequests, 2);
      expect(authorizationsAtA.first, isNull);
      expect(authorizationsAtA.last,
          'Basic ${base64Encode(utf8.encode('fixture-user:fixture-password'))}');
      expect(bRequests, 0,
          reason: 'untrusted TLS must fail before any redirected HTTP request');
      expect(authorizationAtB, isNull,
          reason: 'credentials must never reach the untrusted redirect target');

      final active = CertificateTrustService.createClient('webdav');
      final response = await (await active.getUrl(Uri.parse(aUrl))).close();
      await response.drain<void>();
      expect(aRequests, 3);
      await CertificateTrustService.revoke(serviceId: 'webdav', httpsUrl: aUrl);
      await expectLater(
        Future<HttpClientRequest>.sync(() => active.getUrl(Uri.parse(aUrl))),
        throwsA(anything),
        reason: 'revoke closes previously trusted keep-alive clients',
      );

      final afterRevoke = CertificateTrustService.createClient('webdav');
      await expectLater(
        Future<HttpClientRequest>.sync(
            () => afterRevoke.getUrl(Uri.parse(aUrl))),
        throwsA(anything),
        reason: 'a fresh connection must reject the revoked certificate',
      );
      afterRevoke.close(force: true);
      expect(CertificateTrustService.entries, isEmpty);
      expect(aRequests, 3,
          reason: 'neither the closed nor fresh rejected client sends HTTP');
      expect(bRequests, 0);
    },
        createHttpClient: (context) =>
            _RealHttpOverrides().createHttpClient(context));
  });
}
