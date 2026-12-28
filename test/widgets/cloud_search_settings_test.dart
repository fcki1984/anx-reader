import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/tavily_search.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  testWidgets(
      'open search settings follow the library without forwarding '
      'the local draft or carrying consent between recipients', (tester) async {
    String? recipient = 'one.invalid';
    var revision = 0;
    final requests = <String>[];
    await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        requests.add(req.uri.path);
        await req.drain<void>();
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'revision': ++revision,
          if (recipient != null)
            'search': {
              'baseUrl': 'https://$recipient',
              'hasApiKey': true,
            },
        }));
        await req.response.close();
      });
      SharedPreferences.setMockInitialValues({});
      await LibraryWorkspace.scheduleCloud({
        'url': 'http://127.0.0.1:${server.port}',
        'libraryId': 'entry',
        'generation': '1',
        'deviceId': 'pc',
        'token': 'fixture',
      });
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
      addTearDown(() async {
        SharedPreferences.setMockInitialValues({});
        LibraryWorkspace.simulateRestart();
        await Prefs().initPrefs();
      });
    });
    await tester.pumpWidget(const MaterialApp(
      locale: Locale('zh', 'CN'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: TavilySearchPage(),
    ));
    await tester.pumpAndSettle();
    final t = L10n.of(tester.element(find.byType(TavilySearchPage)));
    final fields = find.byType(TextFormField);
    final toggle = find.byType(SwitchListTile);
    await tester.enterText(fields.first, 'https://draft.invalid');
    await tester.enterText(fields.last, 'local-draft-only');
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);

    Future<void> sync() async {
      await tester.runAsync(() => CloudServiceProfile.reconcile(
            enabled: {'search'},
            current: () => true,
          ));
      await tester.pumpAndSettle();
    }

    await sync();
    expect(fields, findsNothing);
    expect(find.textContaining('one.invalid'), findsOneWidget);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    recipient = 'two.invalid';
    await sync();
    expect(find.textContaining('two.invalid'), findsOneWidget);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    Prefs().saveCloudSyncEnabled(false);
    await tester.pumpAndSettle();
    expect(find.text(t.cloudServicesFailed), findsOneWidget);
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    final save = find.widgetWithText(TextButton, t.commonSave);
    expect(tester.widget<TextButton>(save).onPressed, isNull);
    expect(tester.widget<SwitchListTile>(toggle).onChanged, isNotNull);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    expect(tester.widget<SwitchListTile>(toggle).onChanged, isNull);
    expect(tester.widget<TextButton>(save).onPressed, isNotNull);
    Prefs().saveCloudSyncEnabled(true);
    await tester.pumpAndSettle();
    recipient = null;
    await sync();
    expect(find.text(t.cloudServicesChanged), findsOneWidget);
    expect(tester.widget<SwitchListTile>(toggle).onChanged, isNull);
    expect(TavilySettings.load(localOnly: true).apiKey, isEmpty);
    await CloudServiceProfile.disable('search');
    await tester.pumpAndSettle();
    expect(find.textContaining('draft.invalid'), findsWidgets);
    expect(
        tester.widget<TextField>(find.byType(TextField).last).controller!.text,
        'local-draft-only');
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    expect(TavilySettings.load().enabled, isFalse);
    expect(requests, List.filled(3, '/api/services/config'));
  });
}
