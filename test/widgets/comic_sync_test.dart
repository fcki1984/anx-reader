import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/sync.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const account = {'url': 'https://dav.example.org', 'username': 'reader'};
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setSyncInfo(SyncProtocol.webdav, account);
    Prefs().saveWebdavStatus(true);
  });

  test('CBZ opt-in stays on this device and this WebDAV account', () async {
    final prefs = Prefs();
    expect(prefs.syncComicFiles, isFalse);
    prefs.syncComicFiles = true;
    final key = prefs.comicFileSyncScope!;
    expect(await prefs.buildPrefsBackupMap(), isNot(contains(key)));
    prefs.syncComicFiles = false;
    await prefs.applyPrefsBackupMap({
      key: {'type': 'bool', 'value': true},
    });
    expect(prefs.syncComicFiles, isFalse);
    prefs.syncComicFiles = true;
    prefs.setSyncInfo(SyncProtocol.webdav, {...account, 'username': 'other'});
    expect(prefs.syncComicFiles, isFalse);
    prefs.setSyncInfo(SyncProtocol.webdav, {...account, 'url': 'https://new'});
    expect(prefs.syncComicFiles, isFalse);
    prefs.setSyncInfo(SyncProtocol.webdav, {...account, 'password': 'changed'});
    expect(prefs.syncComicFiles, isTrue);
    expect(
        prefs.allowsComicFilesFor({...account, 'username': 'other'}), isFalse);
    prefs.saveWebdavStatus(false);
    expect(prefs.syncComicFiles, isFalse);
  });

  testWidgets(
      'WebDAV comic transfer toggle defaults off and works with legacy sync',
      (tester) async {
    Prefs().syncV2Enabled = false;
    tester.view.physicalSize = const Size(412, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = ProviderScope(
      child: MaterialApp(
        locale: const Locale('zh', 'CN'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: const Scaffold(body: SyncSetting()),
      ),
    );
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    final title = find.text('同步漫画文件（CBZ）');
    expect(title, findsOneWidget);
    expect(find.textContaining('关闭后仍同步书目和阅读进度'), findsOneWidget);
    expect(Prefs().syncComicFiles, isFalse);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(Prefs().syncComicFiles, isTrue);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(Prefs().syncComicFiles, isFalse);
  });
}
