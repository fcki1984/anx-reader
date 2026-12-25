import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test('ZIP export redacts nested service credentials and local trust state',
      () async {
    final prefs = Prefs();
    await prefs.prefs.setString(
        'webdavInfo',
        jsonEncode({
          'url': 'https://source.invalid/library',
          'username': 'source-user',
          'password': 'source-password',
        }));
    await prefs.prefs.setString(
        'aiConfig_custom',
        jsonEncode({
          'endpoint': 'https://ai.invalid',
          'apiKey': 'source-api-key',
          'auth': {'token': 'source-nested-token'},
          'model': 'safe-model',
        }));
    await prefs.prefs.setString('ocrProviderConfig',
        '{"provider":{"authorization":"source-ocr-auth"}}');
    await prefs.prefs.setString('readStyle', '{"fontSize":20}');
    await prefs.prefs.setBool('trustUserCertificates', true);
    await prefs.prefs.setBool('trustedCertificate.example.invalid', true);

    final backup = await prefs.buildLibraryBackupPrefsMap();
    final text = jsonEncode(backup);
    for (final secret in [
      'source-user',
      'source-password',
      'source-api-key',
      'source-nested-token',
      'source-ocr-auth',
    ]) {
      expect(text, isNot(contains(secret)));
    }
    expect(backup, isNot(contains('webdavInfo')));
    expect(backup, isNot(contains('aiConfig_custom')));
    expect(backup, isNot(contains('ocrProviderConfig')));
    expect(backup, isNot(contains('trustUserCertificates')));
    expect(backup, isNot(contains('trustedCertificate.example.invalid')));
    expect(backup, contains('readStyle'));
  });

  test('new and legacy ZIP restore preserve destination service identity',
      () async {
    final prefs = Prefs();
    const localWebdav =
        '{"url":"https://local.invalid/library","username":"local-user","password":"local-secret"}';
    const localAi =
        '{"endpoint":"https://local-ai.invalid","apiKey":"local-ai-secret"}';
    await prefs.prefs.setString('webdavInfo', localWebdav);
    await prefs.prefs.setString('aiConfig_custom', localAi);

    await prefs.applyLibraryBackupPrefsMap({
      'webdavInfo': {
        'type': 'string',
        'value':
            '{"url":"https://other.invalid","username":"old-user","password":"old-secret"}',
      },
      'aiConfig_custom': {
        'type': 'string',
        'value': '{"endpoint":"https://other-ai.invalid","apiKey":"old-key"}',
      },
      'trustUserCertificates': {'type': 'bool', 'value': true},
      'readStyle': {'type': 'string', 'value': '{"fontSize":21}'},
    });
    expect(prefs.prefs.getString('webdavInfo'), localWebdav);
    expect(prefs.prefs.getString('aiConfig_custom'), localAi);
    expect(prefs.prefs.getBool('trustUserCertificates'), isNull);
    expect(prefs.prefs.getString('readStyle'), '{"fontSize":21}');

    // A fresh device does not import connection credentials from a legacy ZIP.
    SharedPreferences.setMockInitialValues({});
    await prefs.initPrefs();
    await prefs.applyLibraryBackupPrefsMap({
      'webdavInfo': {
        'type': 'string',
        'value':
            '{"url":"https://source.invalid","username":"old-user","password":"old-secret"}',
      },
    });
    expect(prefs.prefs.getString('webdavInfo'), isNull);
  });

  test('general prefs map remains available for WebDAV settings sync',
      () async {
    final prefs = Prefs();
    await prefs.prefs.setString('aiConfig_custom', '{"apiKey":"sync-secret"}');
    expect(await prefs.buildPrefsBackupMap(), contains('aiConfig_custom'));
    expect(await prefs.buildLibraryBackupPrefsMap(),
        isNot(contains('aiConfig_custom')));
  });
  for (final on in [true, false]) {
    test('ZIP in both directions keeps the destination decisions ($on)',
        () async {
      const flags = {
        'cloudSyncEnabled',
        'webdavStatus',
        'autoSync',
        'onlySyncWhenWifi',
        'syncV2Enabled',
        'syncCalibreBridgeEnabled',
        'syncGeneralSettings',
        'syncAppearanceSettings',
        'syncAiHistory',
        'syncAiApiKeys',
        'enableJsForEpub',
        'httpProxyEnabled',
        'developerOptionsEnabled',
        'autoTranslateSelection',
        'isSystemTts',
        'localVectorCloud.enabled',
        'localSyncAccount.account.syncAiApiKeys',
        'localReadingSync.account',
        'localComicFiles.account',
        'localChatScene.chat',
        'autoChatTitles',
        'aiShowFollowUpSuggestions',
        'trustUserCertificates',
        'trustedCertificate.test',
      };
      const strings = {
        'anxCloudInfo',
        'webdavInfo',
        'ftpInfo',
        's3Info',
        'googleDriveInfo',
        'oneDriveInfo',
        'dropboxInfo',
        'customStoragePath',
        'syncProtocol',
        'lastUploadBookDate',
        'lastUploadBookEtag',
        'windowInfo',
        'httpProxyHost',
        'httpProxyTestUrl',
        'aiProviders',
        'aiProvidersV1',
        'aiProvidersV1.custom',
        'aiConfig_old',
        'aiRoute_chat',
        'aiRoute_inline',
        'aiRoute_translate',
        'aiRoute_ocr',
        'aiRoute_title',
        'aiRoute_vision',
        'aiRoute_unknown',
        'aiDefaultModel_custom',
        'selectedAiService',
        'aiTranslateProviderId',
        'aiVisionProviderId',
        'aiTranslateServiceId',
        'aiVisionServiceId',
        'translateService',
        'fullTextTranslateService',
        'translateServiceConfig_deepl',
        'translationMode',
        'bookTranslationModes',
        'localEpubTranslation.hash',
        'localSettingsSource.account',
        'localSyncAccount.legacyOwner',
        'ttsService',
        'onlineTtsService',
        'ttsVoiceModel_system',
        'ttsVoiceModel_remote',
        'onlineTtsConfig_remote',
        'selectedSearchEngineId',
        'searchEngines',
        'ocrProviderConfig',
        'localChatScene.followUpRoute',
        'localTrustedCertificate.v1',
      };
      const lists = {
        'enabledAiTools',
        'aiEnabledTools',
        'translationServices',
        'localChatTools.user'
      };
      Map<String, Object> protected(bool value) => {
            for (final key in flags) key: value,
            for (final key in strings) key: 'secret-$value',
            for (final key in lists) key: ['secret-$value'],
            'httpProxyPort': value ? 8080 : 443,
            'lastServerPort': value ? 5000 : 6000,
            'ttsVolume': value ? 0.3 : 0.7,
          };

      final source = protected(on);
      final destination = protected(!on);
      SharedPreferences.setMockInitialValues({
        ...source,
        'locale': 'zh-CN',
        'readStyle': '{"fontSize":18}',
        'ttsRate': .75,
        'translateTo': 'fr',
        'aiEffort_chat': 'low',
      });
      final prefs = Prefs();
      await prefs.initPrefs();
      final current = await prefs.buildLibraryBackupPrefsMap();
      for (final key in source.keys) {
        expect(current, isNot(contains(key)), reason: key);
      }
      final old = {
        ...current,
        for (final entry in source.entries)
          entry.key: {
            'type': switch (entry.value) {
              bool() => 'bool',
              int() => 'int',
              double() => 'double',
              List() => 'stringList',
              _ => 'string',
            },
            'value': entry.value,
          },
      };

      for (final archive in [current, old]) {
        SharedPreferences.setMockInitialValues(destination);
        await prefs.initPrefs();
        expect(await prefs.applyLibraryBackupPrefsMap(archive), 0);
        for (final key in destination.keys) {
          expect(prefs.prefs.get(key), destination[key], reason: key);
        }
        expect(prefs.prefs.getString('locale'), 'zh-CN');
        expect(prefs.prefs.getString('readStyle'), '{"fontSize":18}');
        expect(prefs.ttsRate, .75);
        expect(prefs.prefs.getString('translateTo'), 'fr');
        expect(prefs.prefs.getString('aiEffort_chat'), 'low');
      }
    });
  }

  test(
      'a malformed list does not partially overwrite or interrupt later settings',
      () async {
    final prefs = Prefs();
    await prefs.prefs.setStringList('statisticsDashboardTiles', ['original']);
    final skipped = await prefs.applyLibraryBackupPrefsMap({
      'statisticsDashboardTiles': {
        'type': 'stringList',
        'value': ['secret-in-damaged-entry', null, 2],
      },
      'ttsVoiceModel_remote': {
        'type': 'stringList',
        'value': [1]
      },
      'locale': {'type': 'string', 'value': 'zh-TW'},
      'validList': {
        'type': 'stringList',
        'value': ['a', 'b']
      },
    });
    expect(skipped, 1);
    expect(prefs.prefs.getStringList('statisticsDashboardTiles'), ['original']);
    expect(prefs.prefs.getStringList('validList'), ['a', 'b']);
    expect(prefs.prefs.getString('locale'), 'zh-TW');
  });
}
