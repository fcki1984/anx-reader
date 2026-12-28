import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/pdf_ocr/vision_ocr.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:anx_reader/page/book_player/pdf/pdf_region_recognition.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_area.dart';
import 'package:image/image.dart' as img;
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_session.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_sheet.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_batch.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:anx_reader/service/pdf_ocr/rapid_ocr.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Local extends Fake implements RapidOcr {
  @override
  Future<bool> isInstalled() async => false;
}

class _Store extends Fake implements OcrStore {
  OcrPage? page;
  @override
  Future<OcrPage?> read(int page) async => this.page;
}

class _Session extends Fake implements PdfOcrSession {
  @override
  final batch = OcrBatch(486, (_) async {});
  @override
  final _Store store = _Store();
  @override
  final local = _Local();
  @override
  bool get storageFailed => false;
  @override
  bool get installFailed => false;
  OcrEngine defaultEngine = OcrEngine.local;
  @override
  Future<OcrConfig> readConfig() async =>
      (url: 'https://mineru.net', token: 'secret-token', engine: defaultEngine);

  final calls = <List<int>>[];
  @override
  Future<void> start(List<int> pages,
      {required bool remote,
      required String url,
      required String token,
      CloudServiceClient? cloud,
      AiProvider? vision,
      Rect? area}) async {
    expect(remote, isTrue);
    expect(url, 'https://mineru.net');
    expect(token, 'secret-token');
    calls.add(pages);
  }
}

Future<L10n> _show(WidgetTester tester, _Session session) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(360, 800);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(MaterialApp(
    localizationsDelegates: L10n.localizationsDelegates,
    supportedLocales: L10n.supportedLocales,
    home: Scaffold(body: PdfOcrSheet(session: session, page: 37)),
  ));
  await tester.pumpAndSettle();
  return L10n.of(tester.element(find.byType(PdfOcrSheet)));
}

void main() {
  test('preview and batch agree on corrections, crops and single page refresh',
      () {
    for (final replace in [true, false]) {
      for (final partial in [true, false]) {
        for (final corrected in [true, false]) {
          final page =
              OcrPage(lines: const [], corrected: corrected, partial: partial);
          expect(skipOcrPage(page, replace: replace),
              corrected || (!replace && !partial));
        }
      }
      expect(skipOcrPage(null, replace: replace), isFalse);
    }
  });

  testWidgets('crop uses displayed page bounds and clamps reversed drags',
      (t) async {
    final bytes =
        Uint8List.fromList(img.encodePng(img.Image(width: 100, height: 150)));
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: const Scaffold(),
    ));
    await t.pumpAndSettle();
    final context = t.element(find.byType(Scaffold));
    final l = L10n.of(context);
    final result = Navigator.push<Rect>(
        context,
        MaterialPageRoute(
            builder: (_) => PdfOcrArea(image: bytes, aspectRatio: 2 / 3)));
    await t.pumpAndSettle();
    final rect = t.getRect(find.byKey(const ValueKey('pdf-ocr-area')));
    final from = rect.center;
    final to = rect.topLeft - const Offset(20, 20);
    await t.dragFrom(from, to - from);
    await t.pumpAndSettle();
    await t.tap(find.text(l.commonOk));
    await t.pumpAndSettle();
    expect(await result, const Rect.fromLTRB(0, 0, .5, .5));
  });

  testWidgets(
      'remote page preview and confirmation are mandatory before starting',
      (tester) async {
    final session = _Session();
    final l = await _show(tester, session);
    expect(find.text(l.pdfOcrLocalInfo), findsOneWidget);
    expect(find.text(l.pdfOcrDownload), findsOneWidget);
    await tester.tap(find.text(l.pdfOcrRange));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '52-37');
    await tester.pumpAndSettle();
    expect(find.text(l.pdfOcrInvalid), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull);
    await tester.enterText(find.byType(TextField), '37-52, 80');
    await tester.tap(find.text(l.pdfOcrRemote));
    await tester.pumpAndSettle();
    expect(find.textContaining('37–52, 80'), findsOneWidget);
    expect(find.textContaining('${l.pdfOcrTotal}  17'), findsOneWidget);
    await tester.ensureVisible(find.text(l.pdfOcrStart));
    await tester.tap(find.text(l.pdfOcrStart));
    await tester.pumpAndSettle();
    expect(find.textContaining('https://mineru.net\n\n'), findsOneWidget);
    expect(session.calls, isEmpty);
    await tester.tap(find.text(l.commonCancel));
    await tester.pumpAndSettle();
    expect(session.calls, isEmpty);
    await tester.tap(find.text(l.pdfOcrStart));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, l.pdfOcrAgree));
    await tester.pumpAndSettle();
    expect(session.calls.single, [...List.generate(16, (i) => i + 37), 80]);
  });

  testWidgets('vision default shows the global model and requires confirmation',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().saveAiProviders(const [
      AiProvider(
          id: 'test',
          title: 'Test',
          model: 'image-model',
          protocol: AiProtocol.openai,
          url: 'https://vision.invalid',
          apiKeys: [AiApiKey(id: 'k', key: 'secret')])
    ]);
    final session = _Session()..defaultEngine = OcrEngine.vision;
    final l = await _show(tester, session);
    expect(find.text('image-model · vision.invalid'), findsOneWidget);
    final pending = recognizePdfRegion(
        tester.element(find.byType(PdfOcrSheet)), Uint8List(3),
        allowCopy: true);
    await tester.pumpAndSettle();
    expect(find.text(l.ocrRegionText), findsOneWidget);
    expect(find.text(l.ocrRegionFormula), findsOneWidget);
    expect(find.text(l.ocrRegionConfirm), findsOneWidget);
    await tester.tap(find.text(l.commonCancel));
    await tester.pumpAndSettle();
    expect(await pending, isNull);
    expect(session.calls, isEmpty);
    await tester.ensureVisible(find.text(l.pdfOcrStart));
    await tester.tap(find.text(l.pdfOcrStart));
    await tester.pumpAndSettle();
    expect(find.textContaining('image-model · vision.invalid\n\n'),
        findsOneWidget);
    await tester.tap(find.text(l.commonCancel));
    await tester.pumpAndSettle();
    expect(session.calls, isEmpty);
    await setAiScenarioEnabled(AiScenario.ocr, false);
    expect(VisionOcr.configured(), isNull);
    await tester.tap(find.text(l.pdfOcrStart));
    await tester.pumpAndSettle();
    expect(find.text(l.aiSceneOff), findsWidgets);
    expect(session.calls, isEmpty);
    await tester.tap(find.text(l.commonOk));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.pdfOcrLocal));
    await tester.pumpAndSettle();
    expect(find.text(l.pdfOcrLocalInfo), findsOneWidget);
  });

  testWidgets('a remote default can be overridden without changing settings',
      (tester) async {
    final session = _Session()..defaultEngine = OcrEngine.mineru;
    final l = await _show(tester, session);
    expect(find.text('https://mineru.net'), findsOneWidget);
    expect(find.text(l.ocrSettingsTitle), findsOneWidget);
    expect(find.textContaining('secret-token'), findsNothing);
    await tester.tap(find.text(l.pdfOcrAll));
    await tester.pumpAndSettle();
    expect(find.text(l.pdfOcrUploadAll), findsOneWidget);
    await tester.tap(find.text(l.pdfOcrStart));
    await tester.pumpAndSettle();
    expect(find.textContaining('https://mineru.net\n\n'), findsOneWidget);
    await tester.tap(find.text(l.commonCancel));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.pdfOcrLocal));
    await tester.pumpAndSettle();
    expect(find.text(l.pdfOcrLocalInfo), findsOneWidget);
    expect((await session.readConfig()).engine, OcrEngine.mineru);
    expect(session.calls, isEmpty);
  });

  testWidgets('local batch confirmation states cached and new page counts',
      (tester) async {
    final session = _Session();
    final l = await _show(tester, session);
    await tester.ensureVisible(find.text(l.pdfOcrDownload));
    await tester.tap(find.text(l.pdfOcrDownload));
    await tester.pumpAndSettle();
    expect(find.textContaining(l.pdfOcrBatchCounts(1, 0)), findsOneWidget);
    await tester.tap(find.text(l.commonCancel));
    await tester.pumpAndSettle();
    expect(session.calls, isEmpty);
  });

  testWidgets(
      'manual corrections cannot be replaced and missing boxes do not promise selection',
      (tester) async {
    final session = _Session();
    session.store.page = const OcrPage(
        lines: [OcrLine(text: 'edited', box: Rect.zero)], corrected: true);
    final l = await _show(tester, session);
    expect(find.text('edited'), findsOneWidget);
    expect(find.text(l.pdfOcrCompare), findsOneWidget);
    expect(find.text(l.pdfOcrReady), findsNothing);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull);
    expect(session.calls, isEmpty);
  });
}
