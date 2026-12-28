import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_session.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_sheet.dart';
import 'package:anx_reader/page/settings_page/ocr.dart';
import 'package:anx_reader/service/pdf_ocr/mineru.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Document extends Fake implements PdfDocument {
  @override
  late final pages = List<PdfPage>.generate(3, (i) => _Page(this, i + 1));
  final renders = <int>[];
}

class _Page extends Fake implements PdfPage {
  _Page(this.document, this.pageNumber);
  @override
  final _Document document;
  @override
  final int pageNumber;
  @override
  double get width => 200;
  @override
  double get height => 200;
  @override
  bool get isLoaded => true;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #render) return super.noSuchMethod(invocation);
    document.renders.add(pageNumber);
    return Future<PdfImage?>.value(PdfImage.createFromBgraData(
        Uint8List(20 * 20 * 4)..fillRange(0, 20 * 20 * 4, 255),
        width: 20,
        height: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late HttpServer server;
  late Directory root;
  late Map<String, dynamic> config;
  late List<({String route, String? version, Map body})> uploads;
  Completer<void>? gate, arrived;
  bool moveAfterPage = false;
  const endpoint = 'https://remote.invalid/file_parse';
  const page = '/api/services/mineru/recognize';
  const probe = '/api/pdf/mineru/test';
  const local = (
    url: 'https://device.invalid',
    token: 'device-key',
    engine: OcrEngine.mineru
  );
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final denied = throwsA(isA<CloudServiceException>());

  Future<void> choose() async => CloudServiceProfile.confirm(
      await CloudServiceProfile.preview(), {'mineru'});
  MineruOcr client() {
    final miner = MineruOcr.cloud(
        CloudServiceProfile.client('mineru'), MineruOcr.cloudUrl!);
    addTearDown(miner.dispose);
    return miner;
  }

  void move() {
    config['mineru']['baseUrl'] = 'https://new.invalid/file_parse';
    config['revision'] = 16;
  }

  setUp(() async {
    uploads = [];
    gate = arrived = null;
    moveAfterPage = false;
    config = {
      'revision': 15,
      'mineru': {'baseUrl': endpoint, 'hasApiKey': true}
    };
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final route = req.uri.path;
      final res = req.response;
      res.headers.contentType = ContentType.json;
      try {
        if (route == '/api/services/config') {
          res.write(jsonEncode(config));
        } else {
          uploads.add((
            route: route,
            version: req.headers.value('x-anx-services-version'),
            body: jsonDecode(body) as Map
          ));
          if (arrived != null && !arrived!.isCompleted) {
            arrived!.complete();
            await gate!.future;
          }
          if (route == page) {
            if (moveAfterPage) move();
            res.write('{"lines":[{"text":"fixture","box":[0.1,0.2,0.3,0.4]}]}');
          } else if (route == probe) {
            res.write('{"ok":true}');
          } else {
            res.statusCode = 404;
          }
        }
        await res.close();
      } on IOException {
        // Device-only mode cancels an active connection.
      }
    });
    root = await Directory.systemTemp.createTemp('ocr-mineru-cloud-');
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    await LibraryWorkspace.scheduleCloud({
      'url': 'http://127.0.0.1:${server.port}',
      'libraryId': 'lib',
      'generation': 'a',
      'deviceId': 'phone',
      'token': 'fixture'
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    await OcrStore.saveConfig(
        url: local.url, token: local.token, engine: local.engine);
    await choose();
  });
  tearDown(() async {
    if (gate != null && !gate!.isCompleted) gate!.complete();
    await server.close(force: true);
    await root.delete(recursive: true);
    messenger.setMockMethodCallHandler(channel, null);
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
  });
  Future<L10n> show(WidgetTester tester, Widget content) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(body: content),
    ));
    for (var i = 0; i < 80 && find.text(endpoint).evaluate().isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 12)));
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.text(endpoint), findsOneWidget);
    expect(find.text(local.url), findsNothing);
    return L10n.of(tester.element(find.byType(Scaffold)));
  }

  testWidgets(
      'a cloud connection test shows only the cloud service and waits for consent',
      (tester) async {
    final l = await show(tester, const OcrSettings(remoteOnly: true));
    expect(find.byType(TextField), findsNothing);
    expect(find.text(l.commonSave), findsNothing);
    await tester.tap(find.text(l.ocrSettingsTest));
    await tester.pumpAndSettle();
    expect(find.textContaining('${l.cloudServicesTitle} · $endpoint'),
        findsOneWidget);
    expect(find.widgetWithText(FilledButton, l.pdfOcrAgree), findsOneWidget);
    await tester.tap(find.text(l.commonCancel));
    await tester.pumpAndSettle();
    expect(uploads, isEmpty);
    await CloudServiceProfile.disable('mineru');
    await tester.pumpAndSettle();
    expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        local.url);
    expect(
        tester.widget<TextField>(find.byType(TextField).last).controller!.text,
        local.token);
  });

  testWidgets(
      'a changed destination is named as such and cannot be tested until reconfirmed',
      (tester) async {
    final api = client();
    move();
    await tester.runAsync(() => expectLater(api.testConnection(), denied));
    final l = await show(tester, const OcrSettings(remoteOnly: true));
    expect(find.text(l.cloudServicesChanged), findsOneWidget);
    final button = tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, l.ocrSettingsTest));
    expect(button.onPressed, isNull);
    expect(uploads, isEmpty);
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets(
      'switching the destination while reading the upload prompt cancels the old action',
      (tester) async {
    final document = _Document();
    final session = (await tester
        .runAsync(() => PdfOcrSession.open('synthetic', document)))!;
    addTearDown(session.dispose);
    final l = await show(tester, PdfOcrSheet(session: session, page: 1));
    await tester.ensureVisible(find.text(l.pdfOcrStart));
    await tester.tap(find.text(l.pdfOcrStart));
    for (var i = 0;
        i < 80 && find.text(l.pdfOcrAgree).evaluate().isEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 12)));
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.pumpAndSettle();
    expect(find.textContaining('${l.cloudServicesTitle} · $endpoint'),
        findsOneWidget);
    expect(uploads, isEmpty);
    await CloudServiceProfile.disable('mineru');
    await tester.tap(find.widgetWithText(FilledButton, l.pdfOcrAgree));
    await tester.pumpAndSettle();
    expect(find.text(l.cloudServicesChanged), findsOneWidget);
    expect(document.renders, isEmpty);
    expect(uploads, isEmpty);
    expect(session.batch.pending, isFalse);
  });

  test(
      'a chosen cloud destination sends only a raster or sample address, never local credentials',
      () async {
    final api = client();
    expect(MineruOcr.cloudReady, isTrue);
    expect(MineruOcr.cloudUrl, endpoint);
    final device = MineruOcr(
        url: local.url,
        token: local.token,
        clientFactory: () => fail('unexpected direct provider request'));
    addTearDown(device.dispose);
    await expectLater(device.testConnection(), denied);
    final image = Uint8List.fromList([1, 2, 3]);
    expect(await api.testConnection(), isTrue);
    final line = (await api.recognize(image)).single;
    expect(line.text, 'fixture');
    expect(line.box, const Rect.fromLTRB(.1, .2, .3, .4));
    expect(uploads.map((v) => v.route), [probe, page]);
    expect(uploads.map((v) => v.version), ['15', '15']);
    expect(uploads.map((v) => v.body), [
      {'baseUrl': endpoint},
      {'png': base64Encode(image)}
    ]);
    expect(await OcrStore.readConfig(), local);
    move();
    await expectLater(api.recognize(image), denied);
    expect(MineruOcr.cloudReady, isFalse);
    expect(MineruOcr.cloudChanged, isTrue);
    await choose();
    expect(MineruOcr.cloudUrl, 'https://new.invalid/file_parse');
    await expectLater(api.recognize(image), denied);
    expect(uploads, hasLength(2));
  });

  test(
      'self-hosted keyless MinerU is selectable and the unconfigured public service stays unavailable',
      () async {
    config['mineru']['hasApiKey'] = false;
    await choose();
    expect(MineruOcr.cloudReady, isTrue);
    expect(await client().testConnection(), isTrue);
    expect(uploads.single.body, {'baseUrl': endpoint});
    config['mineru']['baseUrl'] = 'https://mineru.net';
    expect((await CloudServiceProfile.preview()).group('mineru'), isNull);
    expect(uploads, hasLength(1));
  });

  test(
      'revocation while awaiting a page discards the result and reselecting does not renew old permission',
      () async {
    final old = client();
    gate = Completer<void>();
    arrived = Completer<void>();
    final waiting = expectLater(old.recognize(Uint8List(2)), denied);
    await arrived!.future;
    await CloudServiceProfile.disable('mineru');
    gate!.complete();
    await waiting;
    expect(MineruOcr.cloudUrl, isNull);
    expect(await OcrStore.readConfig(), local);
    await choose();
    await expectLater(old.testConnection(), denied);
    expect(uploads, hasLength(1));
  });

  test(
      'changing destination between two real batch pages pauses the remaining queue without sending them on',
      () async {
    moveAfterPage = true;
    final document = _Document();
    final session = await PdfOcrSession.open('synthetic', document);
    addTearDown(session.dispose);
    await session.start([1, 2, 3],
        remote: true,
        url: endpoint,
        token: '',
        cloud: CloudServiceProfile.client('mineru'));
    expect(session.storageFailed, isFalse);
    expect(document.renders, [1, 2]);
    expect(uploads, hasLength(1));
    expect((await session.store.read(1))?.lines.single.text, 'fixture');
    expect(await session.store.read(2), isNull);
    expect(session.batch.remaining, [2, 3]);
    expect((await session.store.readJob())?['pages'], '2–3');
    expect(await OcrStore.readConfig(), local);
  });
}
