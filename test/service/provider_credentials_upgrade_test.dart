import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/provider_settings_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/settings_webdav.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  for (final history in [
    {
      'known': ['removed'],
      'hadKeys': ['removed']
    },
    {
      'legacyRemoved': ['removed']
    },
  ]) {
    test(
        'credential upgrade respects ${history.keys.first} and refreshes counts',
        () async {
      SharedPreferences.setMockInitialValues({
        'aiConfig_claude': '{"api_key":"local-secret"}',
      });
      final p = Prefs();
      await p.initPrefs();
      p.setSyncInfo(SyncProtocol.webdav, {
        'url': 'https://dav.invalid/',
        'username': 'owner',
        'password': 'fake',
      });
      p.saveWebdavStatus(true);
      await p.resolveLegacySyncPermissions(
          accountScope: p.syncAccountScope!, adopt: true);
      p.syncGeneralSettings = true;
      p.syncAiApiKeys = true;
      final dir = await Directory.systemTemp.createTemp('upgrade-providers');
      final db = await databaseFactory.openDatabase(inMemoryDatabasePath);
      final store = SyncMetaStore(
          dbPathOverride: '${dir.path}/meta.db',
          accountScope: p.syncAccountScope);
      addTearDown(() async {
        await store.close();
        await db.close();
        await dir.delete(recursive: true);
      });
      await store.setKv('opt_provider_history', jsonEncode(history));
      final server = SettingsWebDav();
      for (final peer in ['old', 'older']) {
        server.files['anx/sync_v2/devices/$peer/settings.json'] =
            utf8.encode(jsonEncode({
          'deviceId': peer,
          'entries': {
            'aiProviders': {
              'entry': {
                'type': 'string',
                'value': jsonEncode([
                  for (final id in ['removed', 'new', 'off'])
                    {
                      'id': id,
                      'title': id,
                      'url': 'https://$id.invalid/v1',
                      'protocol': 'openai',
                      'model': 'm',
                      'apiKeys': [
                        {
                          'id': 'key',
                          'key':
                              id == 'removed' ? '$peer-secret' : '$id-secret',
                          'enabled': id != 'off',
                        }
                      ],
                    },
                ]),
              },
            },
          },
        }));
      }
      Future<void> run() async {
        await PreferenceSync(store, PreferenceAccess.current()).sync(
            client: server,
            clock: await store.loadClock(),
            device: 'a',
            peers: ['old', 'older'],
            database: db,
            onUploaded: () {},
            onApplied: () {},
            apply: (_, write) => write());
      }

      await run();
      expect(loadAiProviders().map((p) => p.currentApiKey),
          containsAll(['local-secret', 'new-secret']));
      expect(loadAiProviders().map((p) => p.id), isNot(contains('removed')));
      expect(
          await ProviderSettingsSync.lastCounts(store), (remote: 2, added: 1));
      await run();
      expect(
          await ProviderSettingsSync.lastCounts(store), (remote: 2, added: 0));
      expect(
          await store.getKv('opt_provider_history'), isNot(contains('secret')));
      final pending = await PreferenceSync(store, PreferenceAccess.current())
          .pending(database: () async => db, guard: (write) => write());
      expect(pending.single.field, 'provider.removed');
      expect(pending.single.options, hasLength(3),
          reason:
              'retain the local removal and both older devices’ different keys');
      expect(pending.single.options.join(), isNot(contains('secret')));
      await pending.single
          .resolve(pending.single.options.indexWhere((v) => v.contains('∅')));
      await run();
      expect(loadAiProviders().map((p) => p.id), isNot(contains('removed')));
      expect(p.removedAiProviders, contains('removed'));
    });
  }
}
