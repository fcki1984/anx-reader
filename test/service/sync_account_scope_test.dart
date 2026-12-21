import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/provider_settings_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/settings_webdav.dart';

const _permissions = {
  'syncGeneralSettings',
  'syncAppearanceSettings',
  'syncAiHistory',
  'syncAiApiKeys',
};

Map<String, String> _config(String name, {String password = 'test'}) => {
      'url': 'https://reader.invalid/dav',
      'username': name,
      'password': password,
    };

AiChatHistoryEntry _entry(String text) => AiChatHistoryEntry(
      id: 'shared',
      serviceId: 'test',
      model: 'test',
      createdAt: 1,
      updatedAt: 2,
      completed: true,
      messages: [ChatMessage.humanText(text)],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late final prefs = Prefs();
  late Directory root;

  Future<void> start([Map<String, Object> initial = const {}]) async {
    SharedPreferences.setMockInitialValues(initial);
    await prefs.initPrefs();
  }

  Future<void> restart() => start({
        for (final key in prefs.prefs.getKeys()) key: prefs.prefs.get(key)!,
      });

  String select(String name, {String password = 'test'}) {
    prefs.setSyncInfo(SyncProtocol.webdav, _config(name, password: password));
    return prefs.syncAccountScope!;
  }

  SyncMetaStore store([String? scope]) {
    final meta = SyncMetaStore(
        dbPathOverride: '${root.path}/sync_meta.db', accountScope: scope);
    addTearDown(meta.close);
    return meta;
  }

  List<bool> flags() => [
        prefs.syncGeneralSettings,
        prefs.syncAppearanceSettings,
        prefs.syncAiHistory,
        prefs.syncAiApiKeys,
      ];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('sync-account-');
    testDocumentsPathOverride = (await root.createTemp('docs-')).path;
    testCacheDirOverride = await root.createTemp('cache-');
    await start();
    addTearDown(() async {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await root.delete(recursive: true);
    });
  });

  test(
      'unowned grants and old queues require confirmation, even with a saved URL',
      () async {
    await start({
      'webdavInfo': jsonEncode(_config('a')),
      for (final key in _permissions) key: true,
      'lastUploadBookEtag': 'old',
      'lastUploadBookDate': '2026-01-02T03:04:05.000',
      removedProviderKeys: ['removed'],
      'localRemovedTranslationServices': ['deepl'],
      pendingAiHistoryDeletesKey: '{"chat":42}',
    });
    final a = prefs.syncAccountScope!;
    expect(prefs.legacySyncPermissions, _permissions);
    expect(prefs.hasLegacySyncRecords, isTrue);
    expect(flags(), everyElement(isFalse));
    expect((await AiHistoryStore.readForSync()).deletes, isEmpty);
    expect(prefs.removedAiProviders, isEmpty);
    expect(prefs.removedTranslationServices, isEmpty);
    expect(prefs.lastUploadBookDate, isNull);
    expect(prefs.lastUploadBookEtag, isNull);
    select('b');
    await expectLater(
        prefs.resolveLegacySyncPermissions(accountScope: a, adopt: true),
        throwsStateError);
    expect(flags(), everyElement(isFalse));
    select('a');
    prefs.recordRemovedAiProviders({'new-removal'});
    prefs.lastUploadBookEtag = 'new';
    prefs.syncAppearanceSettings = false;
    await prefs.resolveLegacySyncPermissions(accountScope: a, adopt: true);
    await restart();
    expect(prefs.legacySyncPermissions, isEmpty);
    expect(prefs.hasLegacySyncRecords, isFalse);
    expect(flags(), [true, false, true, true]);
    expect(prefs.lastUploadBookDate, DateTime(2026, 1, 2, 3, 4, 5));
    expect(prefs.lastUploadBookEtag, 'new');
    prefs.lastUploadBookEtag = null;
    expect(prefs.lastUploadBookEtag, isNull);
    expect((await AiHistoryStore.readForSync()).deletes, {'chat': 42});
    expect(prefs.removedAiProviders, {'removed', 'new-removal'});
    expect(prefs.removedTranslationServices, {'deepl'});
    select('b');
    expect(flags(), everyElement(isFalse));
    expect((await AiHistoryStore.readForSync()).deletes, isEmpty);
    expect(prefs.removedAiProviders, isEmpty);
    expect(prefs.removedTranslationServices, isEmpty);
    expect(prefs.lastUploadBookDate, isNull);
    await expectLater(
        prefs.resolveLegacySyncPermissions(
            accountScope: prefs.syncAccountScope!, adopt: true),
        throwsStateError);
    select('a', password: 'rotated');
    expect(prefs.syncAccountScope, a);
    expect(flags(), [true, false, true, true]);
  });

  test('declining legacy permissions never grants them on another login',
      () async {
    await start({
      for (final key in _permissions) key: true,
      pendingAiHistoryDeletesKey: '{"chat":42}',
    });
    expect(prefs.syncAccountScope, isNull);
    expect(flags(), everyElement(isFalse));
    final a = select('a');
    await prefs.resolveLegacySyncPermissions(accountScope: a, adopt: false);
    await restart();
    for (final name in ['a', 'b', 'a']) {
      select(name);
      expect(flags(), everyElement(isFalse));
      expect((await AiHistoryStore.readForSync()).deletes, isEmpty);
      expect(prefs.legacySyncPermissions, isEmpty);
      expect(prefs.hasLegacySyncRecords, isFalse);
    }
  });

  test(
      'auth, service deletion and transfer state are private across ZIP, restart and password rotation',
      () async {
    final a = select('a');
    prefs.syncGeneralSettings = true;
    prefs.syncAppearanceSettings = true;
    prefs.syncAiHistory = true;
    prefs.syncAiApiKeys = true;
    prefs.lastUploadBookDate = DateTime(2026, 3, 20);
    prefs.lastUploadBookEtag = 'first';
    prefs.recordRemovedAiProviders({'shared'});
    expect(prefs.removeTranslationService(TranslateService.deepl), isTrue);
    await prefs.prefs.setString('localSettingsSource.$a', 'private');
    for (final backup in [
      await prefs.buildLibraryBackupPrefsMap(),
      await prefs.buildPrefsBackupMap(),
    ]) {
      expect(backup.keys.where((key) => key.contains(a)), isEmpty);
    }
    final b = select('b');
    expect(b, isNot(a));
    expect(flags(), everyElement(isFalse));
    expect(prefs.lastUploadBookDate, isNull);
    expect(prefs.lastUploadBookEtag, isNull);
    expect(prefs.removedAiProviders, isEmpty);
    expect(prefs.removedTranslationServices, isEmpty);
    await prefs.applyLibraryBackupPrefsMap({
      'localSettingsSource.$a': {'type': 'string', 'value': 'foreign'},
      for (final key in _permissions)
        'localSyncAccount.$b.$key': {'type': 'bool', 'value': true},
    });
    expect(prefs.prefs.getString('localSettingsSource.$a'), 'private');
    expect(flags(), everyElement(isFalse));
    prefs.lastUploadBookEtag = 'second';
    prefs.syncAiHistory = true;
    prefs.saveWebdavStatus(false);
    expect(prefs.syncAccountScope, b);
    await restart();
    expect(prefs.lastUploadBookEtag, 'second');
    expect(flags(), [false, false, true, false]);
    expect(select('a', password: 'different'), a);
    expect(flags(), everyElement(isTrue));
    expect(prefs.lastUploadBookEtag, 'first');
    expect(prefs.lastUploadBookDate, DateTime(2026, 3, 20));
    expect(prefs.removedAiProviders, {'shared'});
    expect(prefs.removedTranslationServices, {'deepl'});
    prefs.setSyncInfo(SyncProtocol.webdav,
        {..._config('a'), 'url': 'https://other.invalid/dav'});
    expect(flags(), everyElement(isFalse));
  });

  test(
      'a fixed account owns caches, reports, decisions and logs, including delayed writes and resets',
      () async {
    const keys = [
      'opt_provider_history',
      'opt_settings_hlc_json',
      'opt_settings_last_hash',
      'opt_ai_tombstones_json',
      'opt_ai_last_ids_json',
      'opt_ai_last_hash',
      'v2_last_uploaded_state_hash',
      'v2_last_published_manifest',
      'review_deletions_decision',
    ];
    final a = select('a');
    final legacy = store();
    final deviceId = await legacy.getOrCreateDeviceId();
    await legacy.setDeviceName('This device');
    final cell = SyncKeyBuilder.readingTimeKey('book', '2026-04-22');
    await legacy.saveReadingTimeState(countersByDevice: {
      'peer': {cell: 110}
    }, appliedTotals: {
      cell: 100
    }, cleared: {
      'peer': {cell: 10}
    }, handled: [
      'token'
    ]);
    for (final key in keys) {
      await legacy.setKv(key, 'old-$key');
    }
    await legacy.saveReport('report-a');
    await legacy.appendLog(level: 'info', summary: 'a');
    await legacy.upsertRemoteDevice(const CachedRemoteDevice(
        deviceId: 'peer',
        deviceName: 'Peer A',
        platform: 'phone',
        lastSeenAt: 'yesterday',
        stateHash: 'state-a',
        cachedStateJson: 'cache-a'));
    await legacy.saveProgressNotice(
        ProgressJumpNotice.fromJson({'bookKey': 'book', 'bookTitle': 'A'}));
    await legacy
        .replaceAllEntityMeta(books: {}, notes: {}, groups: {}, tags: const {
      'tag': SyncTagRecord(
          tagKey: 'tag',
          name: 'Tag A',
          isDeleted: false,
          hlc: HlcTimestamp.zero),
    }, bookTags: {}, themes: {});
    await legacy.close();

    final ma = store(a);
    expect(prefs.hasLegacySyncRecords, isFalse);
    expect(await ma.getOrCreateDeviceId(), deviceId);
    expect(prefs.hasLegacySyncRecords, isTrue);
    expect(await ma.getKv(keys.first), isNull);
    await prefs.resolveLegacySyncPermissions(accountScope: a, adopt: true);
    for (final key in keys) {
      expect(await ma.getKv(key), 'old-$key');
    }
    final mb = store(select('b'));
    expect(await mb.getOrCreateDeviceId(), deviceId);
    expect(await mb.getOrCreateDeviceName(), 'This device');
    expect((await mb.readingDataDirectory).path,
        (await ma.readingDataDirectory).path);
    expect(await mb.reportHistory(), isEmpty);
    expect(await mb.listLogs(), isEmpty);
    expect(await mb.loadRemoteDevices(), isEmpty);
    expect(await mb.loadEntityMeta('tag'), isEmpty);
    expect(await mb.takeProgressNotice('book'), isNull);
    for (final key in keys) {
      expect(await mb.getKv(key), isNull);
    }
    await mb.saveReport('report-b');
    await mb.appendLog(level: 'warning', summary: 'b');
    await mb.upsertRemoteDevice(const CachedRemoteDevice(
        deviceId: 'peer',
        deviceName: 'Peer B',
        platform: 'desktop',
        lastSeenAt: 'today'));
    await mb.setKv(keys.last, 'choice-b');
    await ma.setKv(keys.last, 'late-a');
    expect(await mb.getKv(keys.last), 'choice-b');
    await ma.close();
    await restart();
    select('a');
    final again = store(a);
    expect(await again.getKv(keys.last), 'late-a');
    expect((await again.listLogs()).single.summary, 'a');
    expect((await again.listLogs()).single.level, 'info');
    expect(await again.reportHistory(), ['report-a']);
    expect(
        (await again.loadRemoteDevices())['peer']?.cachedStateJson, 'cache-a');
    expect((await again.loadEntityMeta('tag'))['tag']?['name'], 'Tag A');
    expect((await again.takeProgressNotice('book'))?.bookTitle, 'A');
    await again.resetSyncState();
    await again.close();
    final reopened = store(a);
    for (final key in keys) {
      final discarded = key.endsWith('_hash') || key.endsWith('_manifest');
      expect(
          await reopened.getKv(key),
          discarded
              ? null
              : key == keys.last
                  ? 'late-a'
                  : 'old-$key',
          reason: key);
    }
    expect(await reopened.loadRemoteDevices(), isEmpty);
    expect((await reopened.loadEntityMeta('tag'))['tag']?['name'], 'Tag A');
    expect(await reopened.reportHistory(), ['report-a']);
    expect(await reopened.loadAppliedReadingTotals(), {cell: 100});
    expect(await reopened.loadAllReadingTimeCounters(), {
      'peer': {cell: 110}
    });
    expect(await reopened.loadReadingTimeCleared(), {
      'peer': {cell: 10}
    });
    expect(await reopened.handledTimeDeletes(), {'token'});
    expect((await mb.listKnownDevices()).single.deviceName, 'Peer B');
    expect(await mb.reportHistory(), ['report-b']);
    expect(await mb.getKv(keys.last), 'choice-b');
  });

  for (final migrated in [true, false]) {
    test(
        'A deleting its last provider cannot block B with the same cached ID (migrated=$migrated)',
        () async {
      final ma = store(select('a'));
      final mb = store(select('b'));
      if (migrated) {
        await prefs.resolveLegacySyncPermissions(
            accountScope: mb.accountScope!, adopt: true);
      }
      final server = SettingsWebDav();
      final provider = {
        'id': 'shared',
        'title': 'Custom',
        'url': 'https://provider.invalid',
        'protocol': 'openai',
        'model': 'one',
        'apiKeys': [
          {'id': 'key', 'key': 'dummy'}
        ],
      };
      server.files['anx/sync_v2/devices/peer/settings.json'] =
          utf8.encode(jsonEncode({
        'deviceId': 'peer',
        'schemaVersion': 1,
        'entries': {
          'aiProviders': {
            'hlc': HlcTimestamp(wallTimeMs: 1, counter: 0, nodeId: 'peer')
                .encode(),
            'entry': {
              'type': 'string',
              'value': jsonEncode([provider])
            },
          }
        }
      }));
      Future<void> sync(SyncMetaStore meta) async {
        prefs.syncGeneralSettings = true;
        prefs.syncAiApiKeys = true;
        await SyncOptionalModules.syncSettings(
            client: server,
            metaStore: meta,
            clock: HlcClock(nodeId: 'local'),
            localDeviceId: 'local',
            remoteDeviceIds: ['peer'],
            syncGeneral: true,
            syncApiKeys: true,
            syncAppearance: false);
      }

      await sync(mb);
      expect(loadAiProviders().single.id, 'shared');
      select('a');
      await sync(ma);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(aiProvidersProvider.notifier).deleteProvider('shared');
      expect(prefs.removedAiProviders, {'shared'});
      await sync(ma);
      expect(loadAiProviders(), isEmpty);
      select('b');
      await restart();
      await sync(mb);
      expect(loadAiProviders().single.id, 'shared');
      expect(await ProviderSettingsSync.lastCounts(mb), (remote: 1, added: 1));
      expect(await ProviderSettingsSync.lastCounts(ma), (remote: 1, added: 0));
      // Force a new PUT after the switch. B's locally restored key must not
      // silently appear in A's outgoing document.
      select('a');
      await ma.setKv('opt_settings_last_hash', null);
      await sync(ma);
      expect(server.payload('local'), isNot(contains('dummy')));
      expect(loadAiProviders().single.id, 'shared');
    });
  }
  test('AI delete and review stay on A while B receives its own same ID',
      () async {
    final a = select('a');
    await AiHistoryStore.upsertEntry(_entry('old'));
    await AiHistoryStore.removeEntry('shared');
    await AiHistoryStore.upsertEntry(_entry('late reply'));
    final review = (await AiHistoryStore.readPendingReviews()).single;
    final snapshot = await AiHistoryStore.readForSync();
    expect(snapshot.deletes.keys, ['shared']);
    select('b');
    await expectLater(
        AiHistoryStore.completeSync(
            snapshot: snapshot,
            entries: [_entry('stale')],
            deletedMessages: snapshot.deletedMessages),
        throwsStateError);
    expect(await AiHistoryStore.readHistory(), isEmpty);
    expect(await AiHistoryStore.readPendingReviews(), isEmpty);
    await expectLater(
        AiHistoryStore.resolvePendingReview(review.id, keep: true),
        throwsStateError);
    await AiHistoryStore.upsertEntry(_entry('B'));
    final b = await AiHistoryStore.readForSync();
    expect(b.entries.single.messages.single.contentAsString, 'B');
    expect(b.deletes, isEmpty);
    expect(b.deletedMessages, isEmpty);
    await restart();
    expect((await AiHistoryStore.readForSync()).deletes, isEmpty);
    expect(select('a', password: 'new'), a);
    expect((await AiHistoryStore.readPendingReviews()).single.id, review.id);
    final again = await AiHistoryStore.readForSync();
    expect(again.deletes, snapshot.deletes);
    await AiHistoryStore.completeSync(
        snapshot: again, entries: null, deletedMessages: again.deletedMessages);
    expect((await AiHistoryStore.readForSync()).deletes, isEmpty);
  });

  test('a late AI upload cannot acknowledge A or send its tombstone to B',
      () async {
    final serverA = SettingsWebDav();
    final serverB = SettingsWebDav();
    const local = 'anx/sync_v2/devices/local/ai_history.json';
    const peer = 'anx/sync_v2/devices/peer/ai_history.json';
    final a = select('a');
    final ma = store(a);
    prefs.syncAiHistory = true;
    await AiHistoryStore.upsertEntry(_entry('old'));
    await AiHistoryStore.removeEntry('shared');
    final pending = (await AiHistoryStore.readForSync()).deletes;
    Future<void> sync(SettingsWebDav server, SyncMetaStore meta,
        {void Function()? onUploaded}) async {
      await SyncOptionalModules.syncAiHistory(
          client: server,
          metaStore: meta,
          localDeviceId: 'local',
          remoteDeviceIds: ['peer'],
          localBookIdToKey: {},
          bookKeyToLocalId: {},
          onUploaded: onUploaded);
    }

    serverA.failUpload = true;
    await expectLater(sync(serverA, ma), throwsA(isA<SocketException>()));
    serverA.failUpload = false;
    await expectLater(
        sync(serverA, ma, onUploaded: () => select('b')), throwsStateError);
    final b = prefs.syncAccountScope!;
    expect(prefs.syncAiHistory, isFalse);
    final mb = store(b);
    prefs.syncAiHistory = true;
    serverB.files[peer] = utf8.encode(jsonEncode({
      'deviceId': 'peer',
      'conversations': [_entry('B').toJson()],
    }));
    await restart();
    await sync(serverB, mb);
    expect(
        jsonDecode(utf8.decode(serverB.files[local]!))['tombstones'], isEmpty);
    expect(
        (await AiHistoryStore.readHistory())
            .single
            .messages
            .single
            .contentAsString,
        'B');
    expect((await AiHistoryStore.readForSync()).deletes, isEmpty);
    expect(await mb.getKv('opt_ai_tombstones_json'), '{}');
    select('a');
    expect((await AiHistoryStore.readForSync()).deletes, pending);
    await sync(serverA, ma);
    expect(
        jsonDecode(utf8.decode(serverA.files[local]!))['tombstones'], pending);
    expect((await AiHistoryStore.readForSync()).deletes, isEmpty);
    await ma.close();
    select('b');
    await sync(serverB, mb);
    expect(
        (await AiHistoryStore.readHistory())
            .single
            .messages
            .single
            .contentAsString,
        'B');
    expect(
        jsonDecode(utf8.decode(serverB.files[local]!))['tombstones'], isEmpty);
  });

  test('legacy pending photos survive a switch, a cleanup and confirmation',
      () async {
    final image = base64Encode([4, 5, 6]);
    await AiHistoryStore.upsertEntry(_entry('old'));
    await AiHistoryStore.removeEntry('shared');
    final late = _entry('unseen').copyWith(messages: [
      ChatMessage.human(
          ChatMessageContent.image(data: image, mimeType: 'image/png')),
    ]);
    await AiHistoryStore.upsertEntry(late);
    expect(
        File('$testDocumentsPathOverride/ai_history_review.json').existsSync(),
        isTrue);
    select('b');
    expect(await AiHistoryStore.readPendingReviews(), isEmpty);
    await AiHistoryStore.upsertEntry(_entry('unrelated'));
    final a = select('a');
    await prefs.prefs.remove(pendingAiHistoryDeletesKey);
    expect(prefs.hasLegacySyncRecords, isFalse);
    expect(await AiHistoryStore.readPendingReviews(), isEmpty);
    expect(prefs.hasLegacySyncRecords, isTrue);
    await prefs.resolveLegacySyncPermissions(accountScope: a, adopt: true);
    final restored = (await AiHistoryStore.readPendingReviews()).single;
    expect(jsonEncode((await AiHistoryStore.hydrateEntry(restored)).toJson()),
        contains(image));
    select('b');
    expect(await AiHistoryStore.readPendingReviews(), isEmpty);
    await AiHistoryStore.clear();
    select('a');
    expect(jsonEncode((await AiHistoryStore.hydrateEntry(restored)).toJson()),
        contains(image));
    await AiHistoryStore.resolvePendingReview(restored.id, keep: false);
    expect(Directory('$testDocumentsPathOverride/ai_history_images').listSync(),
        isEmpty);
  });

  test(
      'legacy and fresh AI queues are acknowledged together after confirmation',
      () async {
    await start({pendingAiHistoryDeletesKey: '{"earlier":12}'});
    final a = select('a');
    await AiHistoryStore.upsertEntry(_entry('new'));
    await AiHistoryStore.removeEntry('shared');
    final before = await AiHistoryStore.readForSync();
    expect(before.deletes.keys, ['shared']);
    await prefs.resolveLegacySyncPermissions(accountScope: a, adopt: true);
    await expectLater(
        AiHistoryStore.completeSync(
            snapshot: before,
            entries: null,
            deletedMessages: before.deletedMessages),
        throwsStateError);
    final combined = await AiHistoryStore.readForSync();
    expect(combined.deletes.keys, unorderedEquals(['earlier', 'shared']));
    await AiHistoryStore.completeSync(
        snapshot: combined,
        entries: null,
        deletedMessages: combined.deletedMessages);
    await restart();
    expect((await AiHistoryStore.readForSync()).deletes, isEmpty);
  });

  test('a ZIP restore guards all cached accounts independently and rolls back',
      () async {
    final ma = store(select('a'));
    final mb = store(select('b'));
    expect(await ma.beginLibraryRestore(), isNull);
    await ma.close();
    await mb.close();
    await restart();
    expect(await mb.getKv('library_restored'), '1');
    await mb.setKv('library_restored', null);
    expect(await mb.getKv('library_restored'), isNull);
    final previous = await mb.beginLibraryRestore();
    expect(await mb.getKv('library_restored'), '1');
    await ma.rollbackLibraryRestore(previous);
    expect(await mb.getKv('library_restored'), isNull);
    expect(await ma.getKv('library_restored'), '1');
    await ma.setKv('library_restored', null);
    expect(await ma.getKv('library_restored'), isNull);
    await ma.beginLibraryRestore();
    expect(await ma.getKv('library_restored'), '1');
    expect(await mb.getKv('library_restored'), '1');
  });

  test(
      'a stale review cannot decide an identical pending transcript on another account',
      () async {
    Future<String> createReview(String account) async {
      select(account);
      await AiHistoryStore.upsertEntry(_entry('old'));
      await AiHistoryStore.removeEntry('shared');
      await AiHistoryStore.upsertEntry(_entry('new'));
      return (await AiHistoryStore.readPendingReviews()).single.id;
    }

    final a = await createReview('a');
    final b = await createReview('b');
    expect(b, isNot(a));
    await expectLater(
        AiHistoryStore.resolvePendingReview(a, keep: false), throwsStateError);
    expect((await AiHistoryStore.readPendingReviews()).single.id, b);
    await AiHistoryStore.resolvePendingReview(b, keep: false);
    select('a');
    expect((await AiHistoryStore.readPendingReviews()).single.id, a);
  });

  test('adopting a legacy AI history preserves both sets of prior removals',
      () async {
    const key = 'opt_ai_tombstones_json';
    final legacy = store();
    await legacy.setKv(key, '{"older":1,"same":3}');
    await legacy.close();
    final a = select('a');
    final meta = store(a);
    await meta.setKv(key, '{"same":2,"newer":4}');
    await prefs.resolveLegacySyncPermissions(accountScope: a, adopt: true);
    final expected = {'older': 1, 'same': 3, 'newer': 4};
    expect(jsonDecode((await meta.getKv(key))!), expected);
    await meta.resetSyncState();
    await meta.close();
    await restart();
    expect(jsonDecode((await store(a).getKv(key))!), expected);
    expect(await store(select('b')).getKv(key), isNull);
  });

  test('a damaged legacy AI cache cannot block library metadata migration',
      () async {
    const key = 'opt_ai_tombstones_json';
    final old = store();
    await old.setKv(key, '{truncated');
    await old.setKv('opt_settings_hlc_json', 'settings');
    await old.close();
    final a = select('a');
    final meta = store(a);
    await meta.setKv(key, '{"newer":4}');
    await prefs.resolveLegacySyncPermissions(accountScope: a, adopt: true);
    expect(await meta.getKv('opt_settings_hlc_json'), 'settings');
    expect(jsonDecode((await meta.getKv(key))!), {'newer': 4});
  });

  for (final identical in [false, true]) {
    test(
        'pending replies to one deleted chat survive adoption (identical=$identical)',
        () async {
      Future<void> queue(String reply) async {
        await AiHistoryStore.upsertEntry(_entry('old'));
        await AiHistoryStore.removeEntry('shared');
        await AiHistoryStore.upsertEntry(_entry(reply));
      }

      await queue('prior reply');
      final a = select('a');
      await queue(identical ? 'prior reply' : 'different reply');
      await prefs.resolveLegacySyncPermissions(accountScope: a, adopt: true);
      final reviews = await AiHistoryStore.readPendingReviews();
      expect(reviews.map((e) => e.messages.single.contentAsString),
          unorderedEquals(['prior reply', if (!identical) 'different reply']));
      await AiHistoryStore.resolvePendingReview(reviews.first.id, keep: false);
      await restart();
      expect((await AiHistoryStore.readPendingReviews()).map((e) => e.id),
          reviews.skip(1).map((e) => e.id));
      select('b');
      expect(await AiHistoryStore.readPendingReviews(), isEmpty);
    });
  }
}
