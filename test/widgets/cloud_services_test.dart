import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/cloud_services.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  testWidgets(
      'four locales preview, dismiss, choose and stop a cloud service offline',
      (tester) async {
    var previews = 0;
    await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        expect(req.method, 'GET');
        expect(req.uri.path, '/api/services/config');
        previews++;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'revision': 1,
          'ai': {
            'providers': [
              {
                'id': 'p',
                'baseUrl': 'https://example.invalid/v1',
                'name': 'Example',
                'model': 'm',
                'apiKey': 'secret'
              }
            ]
          },
          'tts': {'engine': 'browser', 'baseUrl': 'https://ignored.invalid'},
          'mineru': {'baseUrl': 'https://mineru.net', 'hasApiKey': false},
          'search': {'baseUrl': ''},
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
        await server.close(force: true);
        SharedPreferences.setMockInitialValues({});
        LibraryWorkspace.simulateRestart();
        await Prefs().initPrefs();
      });
    });
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Future<void> tap(Finder control) async {
      await tester.ensureVisible(control);
      await tester.pumpAndSettle();
      await tester.tap(control);
      await tester.pumpAndSettle();
    }

    for (final locale in const [
      Locale('en'),
      Locale('zh'),
      Locale('zh', 'CN'),
      Locale('zh', 'TW')
    ]) {
      Prefs().saveCloudSyncEnabled(true);
      previews = 0;
      await tester.pumpWidget(MaterialApp(
          key: ValueKey(locale),
          locale: locale,
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: const CloudServicesPage()));
      await tester.pumpAndSettle();
      final t = L10n.of(tester.element(find.byType(CloudServicesPage)));
      expect(find.text(t.cloudServicesTitle), findsOneWidget);
      expect(previews, 0);
      expect(CloudServiceProfile.selected('ai'), isNull);
      final use = find.byKey(const ValueKey('use-ai'));
      final preview = find.text(t.cloudServicesPreview);
      await tester.ensureVisible(preview);
      await tester.tap(preview);
      for (var i = 0; i < 120 && use.evaluate().isEmpty; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(previews, 1);
      expect(use, findsOneWidget);
      expect(find.textContaining('https://example.invalid/v1'), findsOneWidget);
      expect(find.textContaining('secret'), findsNothing);
      expect(find.textContaining('ignored.invalid'), findsNothing);
      expect(CloudServiceProfile.selected('ai'), isNull);
      await tap(use);
      await tap(find.text(t.commonCancel));
      expect(CloudServiceProfile.selected('ai'), isNull);
      await tap(use);
      await tap(find.text(t.commonConfirm));
      expect(CloudServiceProfile.available('ai'), isTrue);
      expect(cloudServicesSummary(t), contains(t.syncPreferenceAi));
      await tester.ensureVisible(find.byKey(const ValueKey('stop-ai')));
      await tester.pumpAndSettle();
      expect(find.textContaining('https://example.invalid/v1'), findsWidgets);
      Prefs().saveCloudSyncEnabled(false);
      await tester.pumpAndSettle();
      expect(CloudServiceProfile.available('ai'), isFalse);
      expect(CloudServiceProfile.selected('ai'), isNotNull);
      await tap(find.byKey(const ValueKey('stop-ai')));
      expect(find.text(t.cloudServicesRestore), findsOneWidget);
      await tap(find.text(t.commonConfirm));
      expect(CloudServiceProfile.selected('ai'), isNull);
      expect(previews, 1);
      expect(tester.takeException(), isNull);
    }
  });
}
