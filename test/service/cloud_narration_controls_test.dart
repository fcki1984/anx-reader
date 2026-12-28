import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_bottom_panels.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/tts/cloud_tts_backend.dart';
import 'package:anx_reader/widgets/reading_page/tts_widget.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('open EPUB and PDF sliders follow a sync and persist user edits',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud({
      'url': 'http://127.0.0.1:12345',
      'libraryId': 'synthetic',
      'generation': 'a',
      'deviceId': 'device',
      'token': 'mock'
    });
    LibraryWorkspace.simulateRestart();
    final prefs = Prefs();
    await prefs.initPrefs();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await prefs.initPrefs();
    });
    await prefs.prefs.setString(
        'localSyncAccount.cloudServices.v1',
        jsonEncode({
          'tts': {
            'config': {
              'revision': 1,
              'engine': 'openai',
              'baseUrl': 'https://voice.invalid/v1',
              'model': 'tts-1',
              'speed': 1.3,
              'voice': 'nova'
            },
            'nonce': 'mock'
          }
        }));
    await CloudTtsProvider.select('cloud');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.ryanheise.audio_session'), (_) async => null);
    await tester.binding.setSurfaceSize(const Size(720, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: Scaffold(
            body: Column(children: [
          const SizedBox(height: 500, child: TtsWidget()),
          PdfTtsPanel(
              isDocumentReady: true,
              onStartTts: () async {},
              onPrevSentence: () async {},
              onNextSentence: () async {},
              onPrevPage: () async {},
              onNextPage: () async {})
        ]))));
    await tester.pumpAndSettle();
    List<Slider> rates() => tester
        .widgetList<Slider>(find.byType(Slider))
        .where((slider) => slider.min == .25)
        .toList();
    expect(rates().map((s) => s.value), [1.3, 1.3]);
    expect(prefs.prefs.containsKey('ttsRate'), isFalse);
    await prefs
        .applyPreferencePatch({'ttsRate': 1.5}, scope: prefs.syncAccountScope!);
    await tester.pumpAndSettle();
    expect(rates().map((s) => s.value), [1.5, 1.5]);
    rates().first.onChanged!(1.25);
    await tester.pumpAndSettle();
    expect(prefs.ttsRate, 1.25);
    expect(rates().map((s) => s.value), [1.25, 1.25]);
    rates().last.onChanged!(.85);
    await tester.pumpAndSettle();
    expect(prefs.ttsRate, .85);
    expect(rates().map((s) => s.value), [.85, .85]);
    await prefs.applyPreferencePatch({'ttsRate': null},
        scope: prefs.syncAccountScope!);
    await tester.pumpAndSettle();
    expect(rates().map((s) => s.value), [1.3, 1.3]);
    expect(prefs.ttsRate, .6);
    const key = 'localSyncAccount.cloudServices.v1';
    final service = jsonDecode(prefs.prefs.getString(key)!);
    service['tts']['config']['speed'] = 1.6;
    service['tts']['config']['voice'] = 'echo';
    service['tts']['nonce'] = 'changed';
    await prefs.prefs.setString(key, jsonEncode(service));
    CloudServiceProfile.changes.value++;
    await tester.pumpAndSettle();
    expect(rates().map((s) => s.value), [1.6, 1.6]);
    expect(find.textContaining('echo'), findsOneWidget);
    expect(prefs.explicitTtsRate, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
