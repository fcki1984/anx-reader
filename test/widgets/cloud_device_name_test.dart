import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/bookshelf/sync_diagnostics_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  testWidgets('device list and unconfirmed rename in four locales',
      (tester) async {
    var connected = false;
    var rejected = true;
    var remote = 'From web';
    var writes = 0;
    final container = (await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('device-name-');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        req.response.headers.contentType = ContentType.json;
        if (!connected || (req.method == 'PATCH' && rejected)) {
          req.response.statusCode = 503;
          req.response.write('{}');
        } else if (req.method == 'PATCH') {
          writes++;
          remote = jsonDecode(body)['deviceName'];
          req.response.write('{"ok":true}');
        } else {
          req.response.write(jsonEncode({
            'currentDeviceId': 'phone',
            'devices': [
              {'deviceId': 'other', 'deviceName': 'Peer'},
              {'deviceId': 'phone', 'deviceName': remote}
            ]
          }));
        }
        await req.response.close();
      });
      testDocumentsPathOverride = root.path;
      SharedPreferences.setMockInitialValues({});
      await LibraryWorkspace.scheduleCloud({
        'url': 'http://127.0.0.1:${server.port}',
        'libraryId': 'library',
        'generation': 'fresh',
        'deviceId': 'phone',
        'token': 'fixture'
      }, deviceName: 'At login');
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
      final scope = ProviderContainer();
      final sync = scope.read(syncProvider.notifier);
      await sync.listSyncLogs();
      addTearDown(() async {
        await sync.closeSyncV2StoreForTesting();
        scope.dispose();
        SyncClientFactory.resetCurrentClient();
        await server.close(force: true);
        testDocumentsPathOverride = null;
        await root.delete(recursive: true);
        SharedPreferences.setMockInitialValues({});
        LibraryWorkspace.simulateRestart();
        await Prefs().initPrefs();
      });
      return scope;
    }))!;
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final locale in const [
      Locale('en'),
      Locale('zh'),
      Locale('zh', 'CN'),
      Locale('zh', 'TW')
    ]) {
      connected = false;
      rejected = true;
      writes = 0;
      remote = 'From web';
      if (locale != const Locale('en')) {
        await tester.runAsync(() => LibraryWorkspace.saveDeviceName(
            LibraryWorkspace.scope!, 'At login'));
      }
      await tester.pumpWidget(UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
              locale: locale,
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              home: Scaffold(
                  body: Consumer(
                      builder: (context, ref, _) => TextButton(
                          onPressed: () =>
                              showSyncDiagnosticsSheet(context, ref),
                          child: const Text('open')))))));
      await tester.pumpAndSettle();
      final t = L10n.of(tester.element(find.text('open')));
      Future<void> wait(Finder finder) async {
        for (var i = 0; i < 120 && finder.evaluate().isEmpty; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 12)));
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(finder, findsOneWidget);
        await tester.pumpAndSettle();
      }

      await tester.tap(find.text('open'));
      await wait(find.text(t.cloudDevicesUnavailable));
      expect(find.text('At login'), findsOneWidget);
      expect(find.text(t.syncV2NoOtherDevices), findsNothing);
      connected = true;
      await tester.tap(find.byIcon(Icons.refresh));
      await wait(find.text('From web'));
      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), ' ');
      await tester.tap(find.text(t.commonSave));
      await tester.pumpAndSettle();
      expect(find.text(t.cloudDeviceNameLength), findsOneWidget);
      await tester.enterText(find.byType(TextFormField), 'Retry');
      await tester.tap(find.text(t.commonSave));
      await wait(find.text(t.cloudDeviceRenameFailed));
      expect(find.text('Retry'), findsOneWidget);
      expect(remote, 'From web');
      expect(writes, 0);
      rejected = false;
      await tester.tap(find.text(t.commonSave));
      await wait(find.descendant(
          of: find.byType(ListTile), matching: find.text('Retry')));
      expect(writes, 1);
      expect(remote, 'Retry');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
  });
}
