import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/narrate.dart';
import 'package:anx_reader/page/settings_page/tavily_search.dart';
import 'package:anx_reader/page/settings_page/translate.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/translate/cloud_translate.dart';
import 'package:anx_reader/service/tts/cloud_tts_backend.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  testWidgets(
      'cloud reading settings keep permission switches separate in four locales',
      (tester) async {
    final requests = <String>[];
    await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        requests.add(req.uri.path);
        await req.drain<void>();
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'revision': 15,
          'translate': {
            'provider': 'custom',
            'baseUrl': 'https://translate.invalid'
          },
          'tts': {
            'engine': 'openai',
            'voice': 'fixture',
            'baseUrl': 'https://audio.invalid'
          },
          'search': {'baseUrl': 'https://search.invalid', 'hasApiKey': true}
        }));
        await req.response.close();
      });
      SharedPreferences.setMockInitialValues({});
      await LibraryWorkspace.scheduleCloud({
        'url': 'http://127.0.0.1:${server.port}',
        'libraryId': 'lib',
        'generation': 'a',
        'deviceId': 'phone',
        'token': 'fixture'
      });
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
      addTearDown(() async {
        SharedPreferences.setMockInitialValues({});
        LibraryWorkspace.simulateRestart();
        await Prefs().initPrefs();
      });
      await CloudServiceProfile.confirm(
          await CloudServiceProfile.preview(), {'translate', 'tts', 'search'});
      await CloudTtsProvider.select('cloud');
    });

    await tester.binding.setSurfaceSize(const Size(340, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final locale in const [
      Locale('en'),
      Locale('zh'),
      Locale('zh', 'CN'),
      Locale('zh', 'TW')
    ]) {
      Future<L10n> show(Widget widget) async {
        await tester.pumpWidget(ProviderScope(
            child: MaterialApp(
                key: ValueKey((locale, widget.runtimeType)),
                locale: locale,
                localizationsDelegates: L10n.localizationsDelegates,
                supportedLocales: L10n.supportedLocales,
                home: Scaffold(body: widget))));
        await tester.pumpAndSettle();
        final t = L10n.of(tester.element(find.byWidget(widget)));
        expect(find.text(t.cloudServicesManaged), findsOneWidget);
        expect(tester.takeException(), isNull);
        return t;
      }

      final t = await show(const TranslateSetting());
      expect(find.text(t.translationAddService), findsNothing);
      final auto = find.text(t.readingPageAutoTranslateSelection);
      await tester.ensureVisible(auto);
      await tester.tap(auto);
      await tester.pumpAndSettle();
      expect(CloudTranslateProvider.autoSelection, isTrue);
      expect(Prefs().autoTranslateSelection, isFalse);
      await tester.tap(auto);
      await tester.pumpAndSettle();
      expect(CloudTranslateProvider.autoSelection, isFalse);

      await show(const NarrateSettings());
      expect(find.textContaining('fixture'), findsOneWidget);
      expect(find.text(t.settingsNarrateGetVoiceList), findsNothing);
      expect(Prefs().ttsService, 'system');

      await show(const TavilySearchPage());
      expect(find.byType(TextFormField), findsNothing);
      expect(find.textContaining('search.invalid'), findsOneWidget);
      await tester.tap(find.text(t.tavilyEnable));
      await tester.pumpAndSettle();
      await tester.tap(find.text(t.commonSave));
      await tester.pumpAndSettle();
      expect(TavilySettings.load().enabled, isTrue);
      expect(TavilySettings.load(localOnly: true).enabled, isFalse);
      expect(SessionTools('chat').web, isFalse);
      await TavilySettings(cloudScope: CloudServiceProfile.scope('search'))
          .save();
    }
    expect(requests, ['/api/services/config']);
  });
}
