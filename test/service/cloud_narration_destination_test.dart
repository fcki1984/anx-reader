import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/settings_page/narrate.dart';
import 'package:anx_reader/providers/tts_providers.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/cloud_tts_backend.dart';
import 'package:anx_reader/service/tts/models/tts_voice.dart';
import 'package:anx_reader/service/tts/narration.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Silent extends Fake implements BaseTts {
  final previews = <String>[];
  bool stopped = false;
  @override
  Future<void> speakPreview(String text, {String? bookHash}) async {
    previews.add('${CloudTtsProvider.currentId}:$text:$bookHash');
  }

  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {
    stopped = true;
  }

  @override
  void detachReader() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Future<void> address(String host, {String voice = 'nova'}) async {
    await Prefs().prefs.setString(
        'localSyncAccount.cloudServices.v1',
        jsonEncode({
          'tts': {
            'config': {
              'revision': 1,
              'engine': 'openai',
              'model': 'tts-1',
              'voice': voice,
              'baseUrl': 'https://$host.invalid/v1'
            },
            'nonce': '$host-$voice',
          }
        }));
    CloudServiceProfile.changes.value++;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud({
      'url': 'http://127.0.0.1:12345',
      'libraryId': 'fixture',
      'generation': 'a',
      'deviceId': 'phone',
      'token': 'mock'
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    await address('first');
    await CloudTtsProvider.select('cloud');
    await address('second');
  });
  tearDown(() async {
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
  });
  Widget app(Locale locale, Widget home) => ProviderScope(
          overrides: [
            ttsVoicesProvider.overrideWith((_) async => const [
                  TtsVoice(
                      shortName: 'on-device',
                      name: 'Local voice',
                      locale: 'en-US')
                ])
          ],
          child: MaterialApp(
            navigatorKey: navigatorKey,
            locale: locale,
            supportedLocales: L10n.supportedLocales,
            localizationsDelegates: L10n.localizationsDelegates,
            home: Scaffold(body: home),
          ));
  for (final locale in [
    const Locale('en'),
    const Locale('zh'),
    const Locale('zh', 'CN'),
    const Locale('zh', 'TW')
  ]) {
    testWidgets(
        '$locale: no silent playback, stale review is discarded, explicit system and cloud choices are respected',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(340, 620));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final engines = <String>[];
      late _Silent latest;
      final handler = TtsHandler.forTesting(
          currentEngine: () {
            engines.add(CloudTtsProvider.currentId);
            return latest = _Silent();
          },
          activate: (_) async => false);
      final book = Narration(
          owner: Object(),
          book: Book.mock(),
          chapter: () => 'synthetic',
          locate: () async => 'test',
          next: () async => '',
          previous: () async => '',
          collect: (_) async => [],
          highlight: (_) async {},
          clear: () {});
      await tester.runAsync(() => lookupL10n(locale));
      await tester.pumpWidget(app(locale, const SizedBox.shrink()));
      await tester.pumpAndSettle();
      final t = L10n.of(navigatorKey.currentContext!);
      expect(t.localeName, locale.toString());
      final initial = handler.open(book);
      await tester.pumpAndSettle();
      expect(find.textContaining(t.ttsReviewDestination), findsOneWidget);
      expect(find.textContaining('second.invalid'), findsOneWidget);
      expect(engines, isEmpty);
      await tester.tap(find.text(t.commonCancel));
      await tester.pumpAndSettle();
      await initial;
      expect(CloudTtsProvider.needsReview, isTrue);
      final stale = handler.play();
      await tester.pumpAndSettle();
      await address('third');
      await tester.tap(find.text(t.cloudServicesTitle));
      await tester.pumpAndSettle();
      await stale;
      expect(engines, isEmpty);
      expect(CloudTtsProvider.needsReview, isTrue);
      final choose = handler.play();
      await tester.pumpAndSettle();
      expect(find.textContaining('third.invalid'), findsOneWidget);
      await tester.tap(find.text(t.cloudServicesTitle));
      await tester.pumpAndSettle();
      await choose;
      expect(engines, ['cloud']);
      expect(CloudTtsProvider.needsReview, isFalse);
      expect(handler.ttsStateNotifier.value, TtsStateEnum.paused);
      final paused = handler.tts as _Silent;
      // A new selection uses the updated voice, without repurposing the
      // paused book's engine or changing its position.
      await address('third', voice: 'alloy');
      await handler.speakPreview('new selection', bookHash: 'A');
      expect(engines, ['cloud', 'cloud']);
      expect(latest.previews, ['cloud:new selection:A']);
      expect(paused.previews, isEmpty);
      expect(handler.tts, same(paused));
      expect(paused.stopped, isFalse);
      await address('fourth');
      final local = handler.play();
      await tester.pumpAndSettle();
      expect(find.textContaining('fourth.invalid'), findsOneWidget);
      await tester.tap(find.text(t.ttsTypeSystem));
      await tester.pumpAndSettle();
      await local;
      expect(paused.stopped, isTrue);
      expect(engines.last, 'system');
      expect(engines.where((e) => e == 'cloud'), hasLength(2));
      expect(CloudTtsProvider.needsReview, isFalse);
      await handler.stop();
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets(
      'open narration settings display the current destination and update without leaving the screen',
      (tester) async {
    await tester.pumpWidget(app(const Locale('en'), const NarrateSettings()));
    await tester.pumpAndSettle();
    final t = L10n.of(navigatorKey.currentContext!);
    expect(find.text(t.ttsReviewDestination), findsOneWidget);
    expect(find.textContaining('second.invalid'), findsOneWidget);
    await address('third');
    await tester.pumpAndSettle();
    expect(find.textContaining('second.invalid'), findsNothing);
    expect(find.textContaining('third.invalid'), findsOneWidget);
    expect(CloudTtsProvider.currentId, 'system');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'selection pronunciation also requires review before any new voice is used',
      (tester) async {
    final voice = _Silent();
    final handler = TtsHandler.forTesting(
        currentEngine: () => voice, activate: (_) async => false);
    await tester.pumpWidget(app(const Locale('en'), const SizedBox.shrink()));
    await tester.pumpAndSettle();
    final t = L10n.of(navigatorKey.currentContext!);
    final pending = handler.speakPreview('selection', bookHash: 'A');
    await tester.pumpAndSettle();
    expect(voice.previews, isEmpty);
    await tester.tap(find.text(t.commonCancel));
    await tester.pumpAndSettle();
    await pending;
    expect(voice.previews, isEmpty);
    final active = handler.speakPreview('original', bookHash: 'B');
    await tester.pumpAndSettle();
    await tester.tap(find.text(t.cloudServicesTitle));
    await tester.pumpAndSettle();
    await active;
    expect(voice.previews, ['cloud:original:B']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'choosing a system voice never changes a saved direct provider voice',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(620, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Prefs().ttsService = 'azure';
    Prefs().setTtsVoiceModel('azure', 'other');
    await CloudTtsProvider.select('system');
    await tester.pumpWidget(app(const Locale('en'), const NarrateSettings()));
    await tester.pumpAndSettle();
    final t = L10n.of(navigatorKey.currentContext!);
    for (final label in [
      t.settingsNarrateGetVoiceList,
      'English',
      'Local voice',
      t.settingsNarrateUseVoice
    ]) {
      final item = find.text(label).first;
      await tester.ensureVisible(item);
      await tester.tap(item);
      await tester.pumpAndSettle();
    }
    expect(Prefs().getTtsVoiceModel('system'), 'on-device');
    expect(Prefs().getTtsVoiceModel('azure'), 'other');
    expect(CloudTtsProvider.currentId, 'system');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
