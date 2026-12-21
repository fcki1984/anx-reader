import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/service/ai/chat_measurement.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/settings_webdav.dart';

AiChatHistoryEntry _entry(String id) => AiChatHistoryEntry(
      id: id,
      serviceId: 'offline',
      model: 'offline',
      createdAt: 1,
      updatedAt: 2,
      completed: true,
      messages: [
        ChatMessage.humanText('Question $id'),
        ChatMessage.ai('Answer')
      ],
    );
String _path(String id) => 'anx/sync_v2/devices/$id/ai_history.json';

class _PausedHistory extends AiHistoryNotifier {
  final paused = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<void> upsert(AiChatHistoryEntry entry) async {
    if (!paused.isCompleted) {
      paused.complete();
      await resume.future;
    }
    await super.upsert(entry);
  }
}

class _ChatRef extends Fake implements WidgetRef {
  _ChatRef(this.container);
  final ProviderContainer container;
  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late SettingsWebDav server;
  late Directory root;
  final prefs = <String, SharedPreferences>{};
  final stores = <String, SyncMetaStore>{};
  void select(String id) {
    testDocumentsPathOverride = '${root.path}/docs-$id';
    testCacheDirOverride = Directory('${root.path}/cache-$id')..createSync();
    Prefs().prefs = prefs[id]!;
  }

  setUp(() async {
    server = SettingsWebDav();
    root = await Directory.systemTemp.createTemp('chat-cleanup');
    for (final id in ['a', 'b']) {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      prefs[id] = Prefs().prefs;
      stores[id] = SyncMetaStore(dbPathOverride: '${root.path}/$id.db');
    }
    select('a');
    addTearDown(() async {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      for (final store in stores.values) {
        await store.close();
      }
      await root.delete(recursive: true);
    });
  });
  Future<void> sync(String id,
      {List<String> peers = const ['a', 'b'],
      void Function()? applied,
      void Function()? uploaded}) async {
    select(id);
    await SyncOptionalModules.syncAiHistory(
        client: server,
        metaStore: stores[id]!,
        localDeviceId: id,
        remoteDeviceIds: peers,
        onApplied: applied,
        onUploaded: uploaded,
        localBookIdToKey: const {},
        bookKeyToLocalId: const {});
  }

  void put(String id, Map<String, dynamic> data) {
    server.files[_path(id)] = Uint8List.fromList(
        utf8.encode(jsonEncode({'conversations': [], ...data})));
  }

  for (final order in [
    ['delete', 'seen'],
    ['seen', 'delete'],
    ['combined']
  ]) {
    test('deletion uses all message fingerprints regardless of order $order',
        () async {
      final original = _entry('sample');
      await AiHistoryStore.upsertEntry(original.copyWith(messages: [
        ...original.messages,
        ChatMessage.humanText('New question'),
      ]));
      final deleted = {
        'tombstones': {original.id: 50}
      };
      final seen = {
        'deletedMessages': {
          original.id: original.messageVersions,
          'unrelated': ['x']
        }
      };
      put('delete', deleted);
      put('seen', seen);
      put('combined', {...deleted, ...seen});
      await sync('a', peers: order);
      expect(await AiHistoryStore.readHistory(), isEmpty);
      final review = (await AiHistoryStore.readPendingReviews()).single;
      expect(review.messages.single.contentAsString, 'New question');
      expect((await AiHistoryStore.readForSync()).deletedMessages.keys,
          [original.id]);
    });
  }

  test(
      'missing or replaced file is identifiable after hydration, save and sync',
      () async {
    final original = _entry('photo').copyWith(messages: [
      ChatMessage.human(ChatMessageContent.multiModal([
        ChatMessageContent.text('Question with photos'),
        ChatMessageContent.image(data: base64Encode([1, 2, 3])),
        ChatMessageContent.image(data: base64Encode([4, 5, 6])),
      ]))
    ]);
    final stored = (await AiHistoryStore.upsertEntry(original)).single;
    final folder = Directory(
        '$testDocumentsPathOverride/${AiHistoryStore.imageCacheDirName}');
    final file = folder.listSync().whereType<File>().first;
    await file.writeAsBytes([7, 8, 9]);
    Future<AiChatHistoryEntry> checkLocal() async {
      final hydrated = await AiHistoryStore.hydrateEntry(stored);
      final msg = hydrated.messages.single as HumanChatMessage;
      final images = extractChatMessageImageBytes(msg);
      expect(images, hasLength(1));
      expect(images.single.first, isNot(7));
      expect(hasMissingChatImage(msg, images), isTrue);
      return hydrated;
    }

    await checkLocal();
    await file.delete();
    final saved = (await AiHistoryStore.upsertEntry(await checkLocal())).single;
    expect(saved.messageVersions, stored.messageVersions);
    await sync('a');
    await sync('b');
    final remote = (await AiHistoryStore.readHistory()).single;
    final msg = remote.messages.single as HumanChatMessage;
    expect(remote.messageVersions, stored.messageVersions);
    expect(extractChatMessageImageBytes(msg), isEmpty);
    expect(hasMissingChatImage(msg, []), isTrue);
    expect(chatMessageDisplayContent(msg, hideImagePlaceholder: true),
        'Question with photos');
    expect(utf8.decode(server.files[_path('a')]!),
        isNot(contains('anx-img-cache')));
  });

  test('a remote cache path cannot attach a different local picture', () async {
    final local =
        (await AiHistoryStore.upsertEntry(_entry('photo').copyWith(messages: [
      ChatMessage.human(ChatMessageContent.image(data: base64Encode([7, 8])))
    ])))
            .single;
    put('b', {
      'conversations': [
        _entry('foreign').copyWith(messages: local.messages).toJson()
      ]
    });
    await sync('a');
    final foreign = (await AiHistoryStore.readHistory())
        .firstWhere((e) => e.id == 'foreign');
    final msg = (await AiHistoryStore.hydrateEntry(foreign)).messages.single
        as HumanChatMessage;
    expect(extractChatMessageImageBytes(msg), isEmpty);
    expect(hasMissingChatImage(msg, []), isTrue);
  });
  test('confirmation checks selected revisions, account and live jobs only',
      () async {
    final a = _entry('sample');
    final b = _entry('second');
    await AiHistoryStore.upsertEntry(a);
    await AiHistoryStore.upsertEntry(b);
    Future<List<AiChatHistoryEntry>?> remove({String? scope, String? active}) =>
        AiHistoryStore.deleteConfirmed([a, b],
            accountScope: scope,
            ordinary: true,
            isReplying: (id) => id == active);
    expect(await remove(scope: 'other'), isNull);
    expect(await remove(active: b.id), isNull);
    await AiHistoryStore.setPinned(b.id, true);
    expect(await remove(), isNull);
    await AiHistoryStore.setPinned(b.id, false);
    expect(await remove(), isNull);
    final newer = await AiHistoryStore.readHistory();
    await AiHistoryStore.upsertEntry(_entry('after'));
    expect((await AiHistoryStore.readForSync()).deletes, isEmpty);
    final kept = await AiHistoryStore.deleteConfirmed(newer,
        accountScope: null, ordinary: true, isReplying: (_) => false);
    expect(kept!.single.id, 'after');
    final snapshot = await AiHistoryStore.readForSync();
    expect(snapshot.ordinaryClears.keys, unorderedEquals(['sample', 'second']));
    expect(snapshot.deletes, isEmpty);
    expect(snapshot.deletedMessages, isEmpty);
  });

  test(
      'ordinary cleaning keeps pinned and archived attachments, tools, role, pins and a live reply',
      () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(aiChatProvider.future);
    final chat = container.read(aiChatProvider.notifier);
    final history = container.read(aiHistoryProvider.notifier);
    for (final id in ['pinned', 'archived', 'replying', 'ordinary']) {
      final item = _entry(id).copyWith(
          pinned: id == 'pinned',
          archived: id == 'archived',
          messages: [
            ChatMessage.human(
                ChatMessageContent.image(data: base64Encode(utf8.encode(id))))
          ]);
      await history.upsert(item);
      await SessionRole(id).select('reader');
      await SessionTools(id).setAllOff(true);
      await ChatPins(id).update({'quote'});
    }
    chat.loadHistoryEntry(history.findById('replying')!);
    final live = StreamController<List<ChatMessage>>();
    final done = chat.startReply(
        live.stream, const AiRoute(providerId: 'test', model: 'test'));
    final targets = (await AiHistoryStore.readHistory())
        .where((e) => !e.pinned && !e.archived && !chat.isSessionReplying(e.id))
        .toList();
    expect(targets.single.id, 'ordinary');
    expect(
        await chat.deleteHistory(targets, accountScope: null, ordinary: true),
        isTrue);
    expect(chat.currentSessionId, 'replying');
    expect(chat.isReplying, isTrue);
    live.add([ChatMessage.ai('continued')]);
    await live.close();
    await done;
    expect(container.read(aiChatProvider).requireValue.single.contentAsString,
        'continued');
    final saved = await AiHistoryStore.readHistory();
    expect(saved.map((e) => e.id),
        unorderedEquals(['pinned', 'archived', 'replying']));
    for (final item in saved) {
      final hydrated = await AiHistoryStore.hydrateEntry(item);
      expect(
          utf8.decode(
              extractChatMessageImageBytes(hydrated.messages.single).single),
          item.id);
      expect(SessionRole(item.id).selection, 'reader');
      expect(SessionTools(item.id).allOff, isTrue);
      expect(ChatPins(item.id).ids, {'quote'});
    }
    expect(SessionRole('ordinary').selection, isNull);
    expect(SessionTools('ordinary').allOff, isFalse);
    expect(ChatPins('ordinary').ids, isEmpty);
    expect(await chat.deleteHistory(saved, accountScope: null, ordinary: false),
        isFalse);
    for (final item in saved) {
      expect(
          await chat.deleteHistory([item], accountScope: null, ordinary: false),
          isTrue);
    }
    expect(await AiHistoryStore.readHistory(), isEmpty);
    expect(chat.currentSessionId, isNull);
    final folder = Directory(
        '$testDocumentsPathOverride/${AiHistoryStore.imageCacheDirName}');
    expect(folder.listSync(), isEmpty);
  });
  Future<void> clean() async {
    final history = await AiHistoryStore.readHistory();
    final kept = await AiHistoryStore.deleteConfirmed(history,
        accountScope: Prefs().syncAccountScope,
        ordinary: true,
        isReplying: (_) => false);
    expect(kept, isEmpty);
  }

  Future<void> restart(String id) async {
    await stores[id]!.close();
    stores[id] = SyncMetaStore(dbPathOverride: '${root.path}/$id.db');
    select(id);
  }

  for (final first in ['a', 'b']) {
    test(
        'ordinary clean keeps concurrent edits, pins, archives and replies ($first first)',
        () async {
      select('b');
      for (final id in [
        'pin',
        'archive',
        'edit',
        'tags',
        'reply',
        'unchanged'
      ]) {
        await AiHistoryStore.upsertEntry(_entry(id).copyWith(messages: [
          ChatMessage.human(ChatMessageContent.image(
              data: base64Encode(utf8.encode('photo-$id')))),
          ChatMessage.ai('Answer'),
        ]));
      }
      for (final id in ['b', 'a', 'b', 'a']) {
        await sync(id);
      }
      await clean();
      server.offline = true;
      await expectLater(sync('a'), throwsA(isA<SocketException>()));
      await restart('a');
      select('b');
      await AiHistoryStore.setPinned('pin', true);
      await AiHistoryStore.setArchived('archive', true);
      await AiHistoryStore.renameEntry('edit', 'Changed offline');
      await AiHistoryStore.setTags('tags', ['new']);
      final reply = (await AiHistoryStore.readHistory())
          .firstWhere((e) => e.id == 'reply');
      await AiHistoryStore.upsertEntry(reply.copyWith(
          messages: [...reply.messages, ChatMessage.humanText('Continue')]));
      await AiHistoryStore.upsertEntry(_entry('new'));
      server.offline = false;
      server.failUpload = true;
      await expectLater(sync(first), throwsA(isA<SocketException>()));
      server.failUpload = false;
      for (final id in [first, 'a', 'b', 'a', 'b']) {
        await sync(id);
      }
      for (final id in ['a', 'b']) {
        await restart(id);
        await sync(id);
        final current = {
          for (final e in await AiHistoryStore.readHistory()) e.id: e
        };
        expect(
            current.keys,
            unorderedEquals(
                ['pin', 'archive', 'edit', 'tags', 'reply', 'new']));
        expect(current['pin']!.pinned, isTrue);
        expect(current['archive']!.archived, isTrue);
        expect(current['edit']!.customTitle, 'Changed offline');
        expect(current['tags']!.tags, ['new']);
        expect(current['reply']!.messages.last.contentAsString, 'Continue');
        expect(await AiHistoryStore.readPendingReviews(), isEmpty);
        if (id == 'b') {
          for (final e in current.values.where((e) => e.id != 'new')) {
            final image = (await AiHistoryStore.hydrateEntry(e)).messages.first;
            expect(utf8.decode(extractChatMessageImageBytes(image).single),
                'photo-${e.id}');
          }
        }
      }
      await AiHistoryStore.deleteConfirmed([
        (await AiHistoryStore.readHistory()).firstWhere((e) => e.id == 'pin')
      ], accountScope: null, ordinary: false, isReplying: (_) => false);
      for (final id in ['b', 'a', 'b']) {
        await sync(id);
        expect((await AiHistoryStore.readHistory()).any((e) => e.id == 'pin'),
            isFalse);
      }
    });
  }

  test('legacy clients see no tombstone, and old copies cannot undo a cleanup',
      () async {
    await AiHistoryStore.upsertEntry(_entry('old'));
    for (final id in ['a', 'b', 'a']) {
      await sync(id);
    }
    final legacy = server.files[_path('b')]!;
    await clean();
    await sync('a');
    final uploaded = jsonDecode(utf8.decode(server.files[_path('a')]!)) as Map;
    expect(uploaded['tombstones'], isEmpty);
    expect(uploaded['ordinaryClears']['old'], hasLength(1));
    expect(uploaded['conversations'], isEmpty);
    expect(jsonEncode(uploaded), isNot(contains('Question old')));
    // An older device keeps and re-uploads its cached copy, ignoring the new key.
    server.files[_path('b')] = legacy;
    await restart('a');
    var applications = 0;
    await sync('a', applied: () => applications++);
    expect(applications, 0);
    expect(await AiHistoryStore.readHistory(), isEmpty);
    await sync('b');
    expect(await AiHistoryStore.readHistory(), isEmpty);
    await restart('b');
    put('legacy', {
      'conversations': [_entry('old').toJson()]
    });
    await sync('b', peers: ['legacy']);
    expect(await AiHistoryStore.readHistory(), isEmpty);
    put('legacy', {
      'conversations': [_entry('old').copyWith(pinned: true).toJson()]
    });
    await sync('b', peers: ['legacy']);
    expect((await AiHistoryStore.readHistory()).single.pinned, isTrue);
  });

  test(
      'ordinary clean stays scoped after switching accounts and rejecting a late response',
      () async {
    void account(String name) => Prefs().setSyncInfo(SyncProtocol.webdav, {
          'url': 'https://reader.invalid/dav',
          'username': name,
          'password': 'fake',
        });
    account('first');
    await AiHistoryStore.upsertEntry(_entry('old'));
    await clean();
    final pending = await AiHistoryStore.readForSync();
    account('second');
    await expectLater(
        AiHistoryStore.completeSync(
            snapshot: pending,
            entries: const [],
            deletedMessages: const {},
            ordinaryClears: pending.ordinaryClears),
        throwsStateError);
    expect((await AiHistoryStore.readForSync()).ordinaryClears, isEmpty);
    account('first');
    expect((await AiHistoryStore.readForSync()).ordinaryClears.keys, ['old']);
  });
  Future<AiChatHistoryEntry> prepareReply({bool explicit = false}) async {
    select('b');
    await AiHistoryStore.upsertEntry(_entry('photo').copyWith(messages: [
      ChatMessage.human(
          ChatMessageContent.image(data: base64Encode([7, 8, 9]))),
      ChatMessage.ai('Before cleanup'),
    ]));
    await AiHistoryStore.upsertEntry(_entry('ordinary'));
    for (final id in ['b', 'a', 'b', 'a']) {
      await sync(id);
    }
    if (explicit) {
      await AiHistoryStore.removeEntry('photo');
    }
    await clean();
    await sync('a');
    select('b');
    return (await AiHistoryStore.readHistory())
        .firstWhere((e) => e.id == 'photo');
  }

  for (final explicit in [false, true]) {
    test(
        'before first save, cancellation keeps the new draft, explicit delete $explicit',
        () async {
      final original = await prepareReply(explicit: explicit);
      final history = _PausedHistory();
      final container = ProviderContainer(overrides: [
        aiHistoryProvider.overrideWith((_) => history),
      ]);
      addTearDown(container.dispose);
      await container.read(aiChatProvider.future);
      await history.refresh();
      final chat = container.read(aiChatProvider.notifier);
      chat.loadHistoryEntry(await AiHistoryStore.hydrateEntry(original));
      const route = AiRoute(providerId: 'test', model: 'test');
      final reply = chat.startReply(
          chat.sendMessageStream('Unsaved question', _ChatRef(container), false,
              scenario: AiScenario.chat,
              route: route,
              imageBytes: Uint8List.fromList([10, 11, 12])),
          route);
      await history.paused.future;
      expect(chat.isReplying, isTrue);
      await sync('b');
      await history.refresh();
      final during = await AiHistoryStore.readHistory();
      final files = Directory(
          '$testDocumentsPathOverride/${AiHistoryStore.imageCacheDirName}');
      final imagesDuring = files.listSync().length;
      final remote = jsonDecode(utf8.decode(server.files[_path('b')]!));
      chat.stopReply();
      history.resume.complete();
      await reply;
      expect(during.map((e) => e.id), explicit ? isEmpty : ['photo']);
      expect(imagesDuring, explicit ? 0 : 1);
      expect(remote['conversations'], isEmpty);
      expect(chat.isReplying, isFalse);
      final local = explicit
          ? (await AiHistoryStore.readPendingReviews()).single
          : (await AiHistoryStore.readHistory()).single;
      final messages = (await AiHistoryStore.hydrateEntry(local)).messages;
      expect(messages, hasLength(explicit ? 2 : 4));
      expect(chatMessageDisplayContent(messages[messages.length - 2]),
          'Unsaved question');
      expect(extractChatMessageImageBytes(messages[messages.length - 2]).single,
          [10, 11, 12]);
      expect(local.completed, isFalse);
      if (!explicit) {
        expect(extractChatMessageImageBytes(messages.first).single, [7, 8, 9]);
      }
      for (final id in ['b', 'a', 'b']) {
        await sync(id);
        final stored = await AiHistoryStore.readHistory();
        if (explicit) {
          expect(stored, isEmpty);
        } else {
          expect(stored.single.id, 'photo');
          expect(stored.single.messages, hasLength(4));
          if (id == 'b') {
            final restored = await AiHistoryStore.hydrateEntry(stored.single);
            expect(extractChatMessageImageBytes(restored.messages.first).single,
                [7, 8, 9]);
            expect(extractChatMessageImageBytes(restored.messages[2]).single,
                [10, 11, 12]);
          }
          expect(
              chatMessageDisplayContent(stored.single.messages[2],
                  hideImagePlaceholder: true),
              'Unsaved question');
        }
      }
    });
  }

  test(
      'reply starting during upload protects only the active copy until cancellation',
      () async {
    final original = await prepareReply();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(aiChatProvider.future);
    final chat = container.read(aiChatProvider.notifier)
      ..loadHistoryEntry(original);
    final events = StreamController<List<ChatMessage>>();
    late Future<void> reply;
    await sync('b', uploaded: () {
      reply = chat.startReply(
          events.stream, const AiRoute(providerId: 'test', model: 'test'));
    });
    final during = await AiHistoryStore.readHistory();
    chat.stopReply();
    await events.close();
    await reply;
    expect(during.map((e) => e.id), ['photo']);
    await sync('b');
    expect(await AiHistoryStore.readHistory(), isEmpty);
    await sync('a');
    expect(await AiHistoryStore.readHistory(), isEmpty);
  });

  test('reply starting during local write aborts cleanup and survives retry',
      () async {
    final original = await prepareReply();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(aiChatProvider.future);
    final chat = container.read(aiChatProvider.notifier)
      ..loadHistoryEntry(original);
    final events = StreamController<List<ChatMessage>>();
    late Future<void> reply;
    ChatMeasurement.onSample = (event, {micros, bytes, index, length}) {
      if (event != 'map') return;
      ChatMeasurement.onSample = null;
      reply = chat.startReply(
          events.stream, const AiRoute(providerId: 'test', model: 'test'));
    };
    try {
      await expectLater(
          sync('b'),
          throwsA(isA<StateError>().having((e) => e.message, 'message',
              'AI reply started during history sync')));
    } finally {
      ChatMeasurement.onSample = null;
    }
    final beforeRetry = await AiHistoryStore.readHistory();
    await sync('b');
    final afterRetry = await AiHistoryStore.readHistory();
    chat.stopReply();
    await events.close();
    await reply;
    expect(
        beforeRetry.map((e) => e.id), unorderedEquals(['photo', 'ordinary']));
    expect(afterRetry.single.id, 'photo');
    final restored = await AiHistoryStore.hydrateEntry(afterRetry.single);
    expect(extractChatMessageImageBytes(restored.messages.first).single,
        [7, 8, 9]);
  });
}
