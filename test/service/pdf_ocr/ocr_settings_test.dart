import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/ocr.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
      'OCR settings keep the default local, replace credentials explicitly and reset keys on endpoint changes',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final root = Directory.systemTemp.createTempSync('anx-ocr-settings-');
    addTearDown(() => root.deleteSync(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => root.path);
    await tester.binding.setSurfaceSize(const Size(340, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Future<void> waitFor(Finder finder) async {
      for (int i = 0; i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 60));
        if (finder.evaluate().isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty) {
          return;
        }
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
      }
      fail('Did not see $finder');
    }

    await tester.pumpWidget(const MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(body: OcrSettings()),
    ));
    await tester.pump();
    await waitFor(find.byType(OcrSettings));
    final l = L10n.of(tester.element(find.byType(OcrSettings)));
    await waitFor(find.text(l.ocrSettingsNotInstalled));
    expect(find.text(l.ocrSettingsCheck), findsOneWidget);
    expect(find.text(l.commonDownload), findsOneWidget);
    expect(find.text(l.ocrSettingsCache), findsOneWidget);
    await tester.tap(find.text(l.pdfOcrRemote));
    await waitFor(find.text(l.ocrSettingsTestHint));
    expect(find.text(l.ocrSettingsRemoteInfo), findsOneWidget);
    final token = tester.widget<TextField>(find.byType(TextField).last);
    expect(token.obscureText, isTrue);
    await tester.enterText(find.byType(TextField).last, 'test-key');
    await tester.enterText(find.byType(TextField).first, 'https://custom.test');
    await tester.pump();
    expect(token.controller!.text, isEmpty);
    await tester.enterText(find.byType(TextField).last, 'another-key');
    await tester.tap(find.text(l.commonSave));
    await waitFor(find.text(l.commonSaved));
    Future<OcrConfig?> saved() => tester.runAsync(
        () => OcrStore.readConfig(supportDirectory: () async => root));
    expect(await saved(), (
      engine: OcrEngine.mineru,
      url: 'https://custom.test',
      token: 'another-key'
    ));
    await tester.tap(find.text(l.pdfOcrAi));
    await waitFor(find.text(l.pdfOcrAiMissing));
    expect(await saved(), (
      engine: OcrEngine.vision,
      url: 'https://custom.test',
      token: 'another-key'
    ));
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text(l.pdfOcrLocal));
    await waitFor(find.text(l.ocrSettingsNotInstalled));
    expect(await saved(), (
      engine: OcrEngine.local,
      url: 'https://custom.test',
      token: 'another-key'
    ));

    await tester.pumpWidget(const MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(body: OcrSettings(key: ValueKey('pdf'), remoteOnly: true)),
    ));
    await waitFor(find.text(l.ocrSettingsTestHint));
    expect(find.text(l.ocrSettingsDefault), findsNothing);
    expect(find.byType(ChoiceChip), findsNothing);
    await tester.enterText(find.byType(TextField).last, 'one-off-setup');
    await tester.tap(find.text(l.commonSave));
    await waitFor(find.text(l.commonSaved));
    expect(await saved(), (
      engine: OcrEngine.local,
      url: 'https://custom.test',
      token: 'one-off-setup'
    ));
  });
}
