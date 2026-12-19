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
}
