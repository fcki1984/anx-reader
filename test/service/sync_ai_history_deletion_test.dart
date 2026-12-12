import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

String _path(String id) => 'anx/sync_v2/devices/$id/ai_history.json';

class _WebDav implements SyncClientBase {
  final files = <String, Uint8List>{};
  bool failUpload = false;
  bool offline = false;
  Future<void> Function()? beforeWrite;

  @override
  Future<Uint8List?> readBytes(String remotePath) async {
    if (offline) throw const SocketException('offline');
    return files[remotePath];
  }

  @override
  Future<RemoteTransferMetadata?> writeBytesAtomic(String path, Uint8List data,
      {CancelToken? cancelToken}) async {
    await beforeWrite?.call();
    if (failUpload) throw const SocketException('interrupted write');
    files[path] = data;
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  Map<String, dynamic> payload(String id) =>
      jsonDecode(utf8.decode(files[_path(id)]!)) as Map<String, dynamic>;

  List<String> ids(String id) => [
        for (final item in payload(id)['conversations']) item['id'] as String,
      ];
}

AiChatHistoryEntry _entry(String id, int ts) => AiChatHistoryEntry(
      id: id,
      updatedAt: ts,
      createdAt: ts,
      messages: [ChatMessage.humanText('Question $id')],
      completed: true,
      bookId: 7,
      customTitle: 'Title $id',
      model: 'test',
      serviceId: 'test',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late _WebDav server;
  late Map<String, SyncMetaStore> stores;
  late Map<String, SharedPreferences> prefs;
  late Directory root;

  void select(String id) {
    testCacheDirOverride = Directory('${root.path}/$id');
    Prefs().prefs = prefs[id]!;
  }

  setUp(() async {
    server = _WebDav();
    stores = {};
    prefs = {};
    root = await Directory.systemTemp.createTemp('sync_history');
    for (final id in ['a', 'b']) {
      stores[id] = SyncMetaStore(dbPathOverride: '${root.path}/$id.db');
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      prefs[id] = Prefs().prefs;
    }
    select('a');
    addTearDown(() async {
      testCacheDirOverride = null;
      for (final store in stores.values) {
        await store.close();
      }
      await root.delete(recursive: true);
    });
  });

  Future<String?> sync(String id, {Set<String> expected = const {}}) {
    select(id);
    return SyncOptionalModules.syncAiHistory(
      client: server,
      metaStore: stores[id]!,
      localDeviceId: id,
      remoteDeviceIds: stores.keys.toList(),
      expectedRemoteDeviceIds: expected,
      localBookIdToKey: const {},
      bookKeyToLocalId: const {},
    );
  }

  Future<List<String>> localIds() async =>
      (await AiHistoryStore.readHistory()).map((e) => e.id).toList();

  test('limit one preserves sole uploaded copy and an existing peer cache',
      () async {
    Prefs().maxAiCacheCount = 1;
    await AiHistoryStore.upsertEntry(_entry('old', 1));
    await sync('a');
    await AiHistoryStore.upsertEntry(_entry('new', 2));
    expect(await localIds(), ['new']);
    await sync('a');
    expect(server.payload('a')['tombstones'], isEmpty);
    expect(server.ids('a'), ['new', 'old']);
    expect(await localIds(), ['new']);
    await sync('b');
    expect(await localIds(), ['new', 'old']);
    expect((await AiHistoryStore.readHistory()).last.customTitle, 'Title old');
    select('a');
    await AiHistoryStore.upsertEntry(_entry('latest', 3));
    await sync('a');
    await sync('b');
    expect(await localIds(), ['latest', 'new', 'old']);
    expect(server.payload('b')['tombstones'], isEmpty);
  });

  test('cache loss, invalid JSON and legacy last IDs do not imply deletion',
      () async {
    await AiHistoryStore.upsertEntry(_entry('keep', 1));
    await sync('a');
    final original = server.files[_path('a')];
    final file = File('${testCacheDirOverride!.path}/ai_history.json');
    await file.delete();
    await sync('a');
    expect(await localIds(), ['keep']);
    await file.writeAsString('{broken');
    await stores['a']!.setKv('opt_ai_last_ids_json', '["keep","unknown"]');
    await sync('a');
    expect(await localIds(), ['keep']);
    expect(server.files[_path('a')], same(original));
    expect(server.payload('a')['tombstones'], isEmpty);
    final backup = testCacheDirOverride!
        .listSync()
        .whereType<File>()
        .singleWhere((f) => f.path.contains('.corrupt.'));
    expect(await backup.readAsString(), '{broken');
  });

  test('damaged timestamps do not beat an intact snapshot or lose other edits',
      () async {
    await AiHistoryStore.upsertEntry(_entry('old', 1));
    await sync('a');
    final file = File('${testCacheDirOverride!.path}/ai_history.json');
    await file.writeAsString(jsonEncode([
      {'id': 'old', 'messages': []},
      _entry('unsynced', 2).toJson(),
    ]));
    await sync('a');
    expect(server.ids('a'), ['unsynced', 'old']);
    expect(server.payload('a')['tombstones'], isEmpty);
    final old = (await AiHistoryStore.readHistory()).last;
    expect(old.updatedAt, 1);
    expect(old.messages, hasLength(1));
  });

  test('explicit deletion survives interrupted upload, restart and cache loss',
      () async {
    await AiHistoryStore.upsertEntry(_entry('remove', 1));
    await AiHistoryStore.upsertEntry(_entry('keep', 2));
    await sync('a');
    await sync('b');
    await AiHistoryStore.removeEntry('remove');
    expect(await Prefs().buildPrefsBackupMap(),
        isNot(contains(pendingAiHistoryDeletesKey)));
    server.failUpload = true;
    await expectLater(sync('b'), throwsA(isA<SocketException>()));
    await stores['b']!.close();
    await testCacheDirOverride!.delete(recursive: true);
    final pending = prefs['b']!.getString(pendingAiHistoryDeletesKey)!;
    SharedPreferences.setMockInitialValues(
        {pendingAiHistoryDeletesKey: pending});
    await Prefs().initPrefs();
    prefs['b'] = Prefs().prefs;
    server.failUpload = false;
    await sync('b');
    expect(server.payload('b')['tombstones'], jsonDecode(pending));
    expect(prefs['b']!.containsKey(pendingAiHistoryDeletesKey), isFalse);
    await sync('a');
    expect(await localIds(), ['keep']);
    expect(server.ids('a'), ['keep']);
    await sync('b');
    expect(await localIds(), ['keep']);
  });

  test('clear only tombstones known entries, retaining old tombstones',
      () async {
    await AiHistoryStore.upsertEntry(_entry('one', 1));
    await AiHistoryStore.upsertEntry(_entry('two', 2));
    await stores['a']!.setKv('opt_ai_tombstones_json', '{"legacy":30}');
    await sync('a');
    await sync('b');
    await AiHistoryStore.clear();
    await sync('b');
    expect((server.payload('b')['tombstones'] as Map).keys,
        unorderedEquals(['legacy', 'one', 'two']));
    await sync('a');
    expect(await localIds(), isEmpty);
    await AiHistoryStore.upsertEntry(_entry('legacy', 25));
    await sync('a');
    expect(await localIds(), isEmpty);
    expect(server.payload('a')['tombstones']['legacy'], 30);
  });

  test('a deletion during upload stays pending until the next sync', () async {
    await AiHistoryStore.upsertEntry(_entry('one', 1));
    await sync('a');
    await sync('b');
    await AiHistoryStore.upsertEntry(_entry('two', 2));
    server.beforeWrite = () async {
      await AiHistoryStore.removeEntry('one');
    };
    await expectLater(sync('b'), throwsStateError);
    expect(await localIds(), ['two']);
    server.beforeWrite = null;
    await sync('b');
    await sync('a');
    expect(await localIds(), ['two']);
    expect(server.payload('a')['tombstones'], contains('one'));
  });

  test('unreadable published snapshots fail without replacing cached data',
      () async {
    await AiHistoryStore.upsertEntry(_entry('safe', 1));
    await sync('a');
    final original = server.files[_path('a')];
    server.offline = true;
    await expectLater(sync('a'), throwsA(isA<SocketException>()));
    server.offline = false;
    await expectLater(sync('a', expected: {'b'}), throwsStateError);
    server.files[_path('b')] = utf8.encode('{"conversations":{}}');
    await expectLater(sync('a'), throwsFormatException);
    expect(server.files[_path('a')], same(original));
    expect(await localIds(), ['safe']);
    Future<String?> settings() => SyncOptionalModules.syncSettings(
          client: server,
          metaStore: stores['a']!,
          localDeviceId: 'a',
          remoteDeviceIds: ['b'],
          expectedRemoteDeviceIds: {'b'},
          clock: HlcClock(nodeId: 'a'),
          syncGeneral: false,
          syncApiKeys: false,
          syncAppearance: true,
        );
    await expectLater(settings(), throwsStateError);
    server.files['anx/sync_v2/devices/b/settings.json'] = utf8.encode('{bad');
    await expectLater(settings(), throwsFormatException);
  });
}
