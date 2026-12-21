import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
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
    testDocumentsPathOverride = '${root.path}/$id-docs';
    testCacheDirOverride = Directory('${root.path}/$id')..createSync();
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
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      for (final store in stores.values) {
        await store.close();
      }
      await root.delete(recursive: true);
    });
  });

  test('pending chat titles follow edits, deletion and the uploaded revision',
      () async {
    final tracker = SyncDirtyTracker.instance;
    tracker.resetForTesting();
    addTearDown(tracker.resetForTesting);
    await AiHistoryStore.upsertEntry(_entry('old', 10));
    await AiHistoryStore.upsertEntry(_entry('new', 20));
    final started = tracker.localRevision;
    await AiHistoryStore.renameEntry('new', 'Edited');
    tracker.markSyncedUpTo(started, clearAiHistory: true);
    expect(tracker.changedChats.single.title, 'Edited');
    await AiHistoryStore.removeEntry('new');
    expect(tracker.changedChats.single.removed, isTrue);
    await AiHistoryStore.clear();
    expect(tracker.changedChats, isEmpty);
  });

  Future<String?> sync(
    String id, {
    Set<String> expected = const {},
    Map<int, String> books = const {},
    void Function()? applied,
    void Function()? uploaded,
  }) {
    select(id);
    return SyncOptionalModules.syncAiHistory(
      client: server,
      metaStore: stores[id]!,
      localDeviceId: id,
      remoteDeviceIds: stores.keys.toList(),
      expectedRemoteDeviceIds: expected,
      localBookIdToKey: books,
      bookKeyToLocalId: {for (final e in books.entries) e.value: e.key},
      onApplied: applied,
      onUploaded: uploaded,
    );
  }

  Future<List<String>> localIds() async =>
      (await AiHistoryStore.readHistory()).map((e) => e.id).toList();

  Future<AiChatHistoryEntry> prime() async {
    final entry = _entry('shared', 10).copyWith(messages: [
      ChatMessage.humanText('Question'),
      ChatMessage.ai('Seen'),
    ]);
    await AiHistoryStore.upsertEntry(entry);
    for (final id in ['a', 'b', 'a', 'b']) {
      await sync(id);
    }
    return entry;
  }

  for (final delta in [-1, 0, 1]) {
    for (final first in ['a', 'b']) {
      test('deleted vs offline continuation: delta $delta, $first first',
          () async {
        final entry = await prime();
        await AiHistoryStore.removeEntry('shared');
        final ts = jsonDecode(
                prefs['b']!.getString(pendingAiHistoryDeletesKey)!)['shared']
            as int;
        select('a');
        await AiHistoryStore.upsertEntry(
            entry.copyWith(updatedAt: ts + delta, messages: [
          ...entry.messages,
          ChatMessage.humanText('Question'),
          ChatMessage.ai('Unseen'),
        ]));
        server.offline = true;
        await expectLater(sync(first), throwsA(isA<SocketException>()));
        server.offline = false;
        if (first == 'a') await sync('a');
        await sync('b');
        expect(await localIds(), isEmpty);
        expect(await AiHistoryStore.readPendingReviews(), isEmpty);
        server.failUpload = true;
        await expectLater(sync('a'), throwsA(isA<SocketException>()));
        expect(
            (await AiHistoryStore.readHistory()).single.messages, hasLength(4));
        server.failUpload = false;
        for (final id in ['a', 'b', 'a', 'b', 'a', 'b']) {
          await sync(id);
          expect(await localIds(), isEmpty);
          expect(server.ids(id), isEmpty);
          expect(jsonEncode(server.payload(id)), isNot(contains('Unseen')));
        }
        await stores['a']!.close();
        select('a');
        final review = (await AiHistoryStore.readPendingReviews()).single;
        expect(review.id, isNot(entry.id));
        expect(review.customTitle, isNull);
        expect(review.messages.map((e) => e.contentAsString),
            ['Question', 'Unseen']);
        final saved = await AiHistoryStore.resolvePendingReview(review.id,
            keep: delta != 0);
        expect(saved?.id, delta == 0 ? isNull : review.id);
        expect(await AiHistoryStore.readPendingReviews(), isEmpty);
        await expectLater(
            AiHistoryStore.resolvePendingReview(review.id, keep: true),
            throwsStateError);
        for (final id in ['a', 'b', 'a', 'b']) {
          await sync(id);
          expect(await localIds(), [if (delta != 0) review.id]);
          expect(jsonEncode(server.payload(id)), isNot(contains('Seen')));
          expect(await AiHistoryStore.readPendingReviews(), isEmpty);
        }
      });
    }
  }

  test('rename alone cannot revive or quarantine an old chat', () async {
    await prime();
    await AiHistoryStore.clear();
    await sync('b');
    select('a');
    await AiHistoryStore.renameEntry('shared', 'Different title');
    await sync('a');
    expect(await localIds(), isEmpty);
    expect(await AiHistoryStore.readPendingReviews(), isEmpty);
  });

  test('a late third peer isolates only its unobserved branch and draft',
      () async {
    final entry = await prime();
    stores['c'] = SyncMetaStore(dbPathOverride: '${root.path}/c.db');
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    prefs['c'] = Prefs().prefs;
    await sync('c');
    await AiHistoryStore.upsertEntry(
        entry.copyWith(updatedAt: 12, completed: false, messages: [
      ...entry.messages,
      ChatMessage.humanText('Draft question'),
      ChatMessage.ai('unfinished'),
    ]));
    select('b');
    await AiHistoryStore.removeEntry(entry.id);
    await sync('b');
    await sync('a');
    await sync('c');
    final review = (await AiHistoryStore.readPendingReviews()).single;
    expect(review.completed, isFalse);
    expect(review.messages.map((m) => m.contentAsString),
        ['Draft question', 'unfinished']);
    await AiHistoryStore.upsertEntry(entry.copyWith(updatedAt: 13, messages: [
      ...entry.messages,
      ChatMessage.humanText('Draft question'),
      ChatMessage.ai('finished'),
    ]));
    await expectLater(
        AiHistoryStore.resolvePendingReview(review.id, keep: false),
        throwsStateError);
    expect(await localIds(), isEmpty);
    expect(
        (await AiHistoryStore.readPendingReviews())
            .single
            .messages
            .last
            .contentAsString,
        'finished');
    await sync('c');
    expect(server.ids('c'), isEmpty);
  });

  test('legacy timestamp-only deletion isolates uncertain local content',
      () async {
    final entry = await prime();
    server.files[_path('b')] = utf8.encode(jsonEncode({
      'conversations': [],
      'tombstones': {'shared': 20},
    }));
    select('a');
    await AiHistoryStore.upsertEntry(entry.copyWith(updatedAt: 19, messages: [
      ...entry.messages,
      ChatMessage.humanText('unsent'),
    ]));
    await sync('a');
    expect(await localIds(), isEmpty);
    expect(server.ids('a'), isEmpty);
    expect(
        (await AiHistoryStore.readPendingReviews())
            .single
            .messages
            .last
            .contentAsString,
        'unsent');
    expect(jsonEncode(server.payload('a')), isNot(contains('unsent')));
  });

  test(
      'two image placeholders have different versions; pending image survives pruning',
      () async {
    ChatMessage image(int v) => ChatMessage.human(ChatMessageContent.image(
        data: base64Encode([v, 5, 6]), mimeType: 'image/png'));
    final entry = _entry('photo', 1).copyWith(messages: [image(1)]);
    await AiHistoryStore.upsertEntry(entry);
    await sync('a');
    await sync('b');
    expect(jsonEncode(server.payload('b')), isNot(contains('anx-img-cache')));
    await AiHistoryStore.removeEntry('photo');
    await sync('b');
    select('a');
    await AiHistoryStore.upsertEntry(entry.copyWith(messages: [image(2)]));
    await sync('a');
    expect(await localIds(), isEmpty);
    final review = (await AiHistoryStore.readPendingReviews()).single;
    final hydrated = await AiHistoryStore.hydrateEntry(review);
    expect(jsonEncode(hydrated.toJson()), contains(base64Encode([2, 5, 6])));
    await AiHistoryStore.resolvePendingReview(review.id, keep: false);
    final images = Directory('$testDocumentsPathOverride/ai_history_images');
    expect(images.listSync(), isEmpty);
  });

  test(
      'an old peer forwarding a newer timestamp cannot revive a reviewed version',
      () async {
    final entry = await prime();
    await AiHistoryStore.removeEntry('shared');
    await sync('b');
    select('a');
    final late = entry.copyWith(
        updatedAt: DateTime.now().millisecondsSinceEpoch + 100000,
        messages: [
          ...entry.messages,
          ChatMessage.humanText('Following up'),
        ]);
    await AiHistoryStore.upsertEntry(late);
    await sync('a');
    final review = (await AiHistoryStore.readPendingReviews()).single;
    await AiHistoryStore.resolvePendingReview(review.id, keep: false);
    await AiHistoryStore.upsertEntry(late);
    server.files[_path('b')] = utf8.encode(jsonEncode({
      'conversations': [late.toJson()],
      'tombstones': {},
    }));
    await sync('a');
    expect(await AiHistoryStore.readPendingReviews(), isEmpty);
    expect(await localIds(), isEmpty);
    expect(server.ids('a'), isEmpty);
  });

  test('an open chat keeps its local image when a peer continues offline',
      () async {
    final image = base64Encode([4, 5, 6]);
    final shared = _entry('photo', 1).copyWith(messages: [
      ChatMessage.human(ChatMessageContent.multiModal([
        ChatMessageContent.text('What is this?'),
        ChatMessageContent.image(data: image, mimeType: 'image/png'),
      ])),
      ChatMessage.ai('A flower'),
    ]);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(aiChatProvider.future);
    final chat = container.read(aiChatProvider.notifier);
    final history = container.read(aiHistoryProvider.notifier);
    await history.upsert(shared);
    chat.loadHistoryEntry(shared);
    await sync('a');
    await sync('b');
    final remote = (await AiHistoryStore.readHistory()).single;
    await AiHistoryStore.upsertEntry(remote.copyWith(updatedAt: 2, messages: [
      ...remote.messages,
      ChatMessage.humanText('What colour?'),
      ChatMessage.ai('Pink'),
    ]));
    await sync('b');
    await sync('a');
    await history.refresh();
    final messages = container.read(aiChatProvider).requireValue;
    expect(messages.last.contentAsString, 'Pink');
    expect(jsonEncode(messages.first.toMap()), contains(image));
    expect(jsonEncode(server.payload('a')), isNot(contains(image)));
  });

  test('same local image matches the synced placeholder at deletion', () async {
    final entry = _entry('photo', 1).copyWith(messages: [
      ChatMessage.human(ChatMessageContent.image(
          data: base64Encode([4, 5, 6]), mimeType: 'image/png')),
      ChatMessage.ai('Seen'),
    ]);
    await AiHistoryStore.upsertEntry(entry);
    await sync('a');
    await sync('b');
    await sync('a');
    expect((await AiHistoryStore.readHistory()).single.messages, hasLength(2));
    select('b');
    await AiHistoryStore.removeEntry('photo');
    await sync('b');
    await sync('a');
    expect(await AiHistoryStore.readPendingReviews(), isEmpty);
    expect(await localIds(), isEmpty);
  });

  test('a local summary never syncs and is pruned with a removed chat',
      () async {
    await AiHistoryStore.upsertEntry(_entry('old', 1));
    await AiHistoryStore.upsertEntry(_entry('keep', 2));
    await Prefs()
        .prefs
        .setString('${localChatSummaryPrefix}old', 'private summary');
    await Prefs()
        .prefs
        .setString('${localChatSummaryPrefix}keep', 'other summary');
    await sync('a');
    expect(utf8.decode(server.files[_path('a')]!),
        isNot(contains('private summary')));
    await AiHistoryStore.removeEntry('old');
    expect(Prefs().prefs.getString('${localChatSummaryPrefix}old'), isNull);
    expect(Prefs().prefs.getString('${localChatSummaryPrefix}keep'),
        'other summary');
    await AiHistoryStore.clear();
    expect(Prefs().prefs.getString('${localChatSummaryPrefix}keep'), isNull);
  });

  test('legacy history and local images survive migration and cache cleanup',
      () async {
    final cache = testCacheDirOverride!;
    final oldFile = File('${cache.path}/ai_history.json');
    final images = Directory('${cache.path}/ai_history_images')..createSync();
    final bytes = [123, 45, 70];
    await File('${images.path}/img_old.png').writeAsBytes(bytes);
    final oldEntry = _entry('legacy', 42).copyWith(messages: [
      ChatMessage.humanText('Question'),
      ChatMessage.human(ChatMessageContent.image(
          data: 'anx-img-cache://img_old.png', mimeType: 'image/png')),
    ]);
    final original = jsonEncode([oldEntry.toJson()]);
    await oldFile.writeAsString(original);
    await AiHistoryStore.ensureMigrated();
    final migrated = (await AiHistoryStore.readHistory()).single;
    expect(migrated.toJson(), oldEntry.toJson());
    expect(await oldFile.readAsString(), original);
    await cache.delete(recursive: true);
    final stored = (await AiHistoryStore.readHistory()).single;
    final hydrated = await AiHistoryStore.hydrateEntry(stored);
    expect(jsonEncode(hydrated.toJson()), contains(base64Encode(bytes)));
    await oldFile.parent.create(recursive: true);
    await oldFile.writeAsString(original);
    await AiHistoryStore.clear();
    expect(await AiHistoryStore.readHistory(), isEmpty,
        reason: 'clear cannot cause the legacy cache to be imported again');
  });

  test(
      'title compare-and-set respects manual rename, deletion and stale drafts',
      () async {
    final notifier = AiHistoryNotifier();
    addTearDown(notifier.dispose);
    final draft = _entry('chat', 10).copyWith(clearCustomTitle: true);
    await notifier.upsert(draft);
    expect(
        await notifier.setGeneratedTitle('chat', 'Generated',
            expectedTitle: null),
        isTrue);
    expect(
        await notifier.setGeneratedTitle('chat', 'Stale', expectedTitle: null),
        isFalse);
    await notifier.rename('chat', 'Manual');
    expect(
        await notifier.setGeneratedTitle('chat', 'Late',
            expectedTitle: 'Generated'),
        isFalse);
    await notifier.setPinned('chat', true);
    await notifier.setArchived('chat', true);
    expect(notifier.findById('chat')!.updatedAt, 10);
    await notifier.upsert(draft.copyWith(updatedAt: 20));
    final saved = notifier.findById('chat')!;
    expect(saved.displayTitle, 'Manual');
    expect(saved.generatedTitle, 'Generated');
    expect(saved.pinned && saved.archived, isTrue);
    await notifier.remove('chat');
    expect(
        await notifier.setGeneratedTitle('chat', 'Late',
            expectedTitle: 'Generated'),
        isFalse);
    expect(await localIds(), isEmpty);
  });

  test('book key survives missing books and unrelated numeric IDs', () async {
    await AiHistoryStore.upsertEntry(_entry('old', 1));
    await sync('a', books: {7: 'md5:original'});
    expect((await AiHistoryStore.readHistory()).single.bookKey, 'md5:original');
    await sync('b', books: {7: 'md5:unrelated'});
    final unresolved = (await AiHistoryStore.readHistory()).single;
    expect(unresolved.bookId, isNull);
    expect(unresolved.bookKey, 'md5:original');
    expect(
        server.payload('b')['conversations'].single['bookKey'], 'md5:original');
    expect(
        server.payload('b')['conversations'].single, isNot(contains('bookId')));
    await sync('b', books: {9: 'md5:original'});
    expect((await AiHistoryStore.readHistory()).single.bookId, 9);
  });

  test('late naming results and stale streams keep manual tag edits', () async {
    final notifier = AiHistoryNotifier();
    addTearDown(notifier.dispose);
    final draft = _entry('tags', 10).copyWith(clearCustomTitle: true);
    expect(draft.toJson(), isNot(contains('customTags')));
    await notifier.upsert(draft);
    await notifier
        .setTags('tags', ['  #诗歌，韵律', 'Close  Reading', 'close reading']);
    expect(
        await notifier.setGeneratedTitle('tags', 'Poetry',
            expectedTitle: null, tags: ['Poem']),
        isTrue);
    await notifier.upsert(draft.copyWith(updatedAt: 20));
    final saved = notifier.findById('tags')!;
    expect(saved.tags, ['诗歌', '韵律', 'Close Reading']);
    expect(saved.generatedTitle, 'Poetry');
    expect(saved.updatedAt, 20);
    await notifier.setTags('tags', const []);
    await notifier.rename('tags', 'Manual');
    expect(
        await notifier.setGeneratedTitle('tags', 'Late',
            expectedTitle: 'Poetry', tags: ['stale']),
        isFalse);
    final restored = (await AiHistoryStore.readHistory()).single;
    expect(restored.customTags, isEmpty);
    expect(restored.displayTitle, 'Manual');
  });

  test('offline tag removal survives a new title, a retry and an older peer',
      () async {
    final draft = _entry('tags', 1).copyWith(clearCustomTitle: true);
    await AiHistoryStore.upsertEntry(draft);
    await AiHistoryStore.setGeneratedTitle('tags', 'First',
        expectedTitle: null, tags: ['Initial']);
    await sync('a');
    await sync('b');
    expect((await AiHistoryStore.readHistory()).single.tags, ['Initial']);
    await AiHistoryStore.setTags('tags', ['Manual']);
    await sync('b');
    await sync('a');
    expect((await AiHistoryStore.readHistory()).single.tags, ['Manual']);
    await AiHistoryStore.setTags('tags', []);
    server.offline = true;
    await expectLater(sync('a'), throwsA(isA<SocketException>()));
    server.offline = false;
    select('b');
    await AiHistoryStore.renameEntry('tags', 'Retitled');
    await sync('b');
    for (final id in ['a', 'b', 'a']) {
      await sync(id);
      final local = (await AiHistoryStore.readHistory()).single;
      expect(local.customTags, isEmpty);
      expect(local.tags, isEmpty);
      expect(local.displayTitle, 'Retitled');
      expect(local.generatedTags, ['Initial']);
    }
    // Older builds don't serialize either tag list when continuing a chat.
    final old = server.payload('b');
    old['conversations'].single
      ..remove('generatedTags')
      ..remove('customTags')
      ..['updatedAt'] = 999;
    server.files[_path('b')] = Uint8List.fromList(utf8.encode(jsonEncode(old)));
    await sync('a');
    final restored = (await AiHistoryStore.readHistory()).single;
    expect(restored.generatedTags, ['Initial']);
    expect(restored.customTags, isEmpty);
    expect(restored.updatedAt, 999);
  });

  for (final encoded in [false, true]) {
    test('stream checkpoints converge to one final reply (encoded: $encoded)',
        () async {
      String reply(String text) => encoded
          ? "<reply text_b64='${Uri.encodeComponent(base64Encode(utf8.encode(text)))}'/>"
          : text;
      AiChatHistoryEntry chunk(int tick, String answer, {bool done = false}) =>
          _entry('stream', 1).copyWith(
            updatedAt: tick,
            messages: [
              ChatMessage.humanText('What happens next?'),
              ChatMessage.ai(reply(answer)),
            ],
            completed: done,
            usage: done ? const {1: AiMessageUsage(outputTokens: 6)} : const {},
          );
      await AiHistoryStore.upsertEntry(chunk(1, 'The'));
      await sync('a');
      await sync('b');
      select('a');
      // B still holds the first checkpoint when A sends a longer one.
      await AiHistoryStore.upsertEntry(chunk(2, 'The fox'));
      await sync('a');
      await sync('b');
      final draft = (await AiHistoryStore.readHistory()).single;
      expect(draft.completed, isFalse);
      expect(draft.messages.map((e) => e.contentAsString),
          ['What happens next?', reply('The fox')]);
      select('a');
      await AiHistoryStore.upsertEntry(
          chunk(3, 'The fox says goodbye.', done: true));
      for (final id in ['a', 'b', 'a', 'b']) {
        await sync(id);
        final current = (await AiHistoryStore.readHistory()).single;
        expect(current.completed, isTrue);
        expect(current.messages.map((e) => e.contentAsString),
            ['What happens next?', reply('The fox says goodbye.')]);
        expect(current.usageForMessage(1)?.outputTokens, 6);
        expect(current.messageParents, isEmpty);
      }
    });
  }

  test(
      'independent metadata and offline branches converge once on both devices',
      () async {
    final shared = _entry('concurrent', 1).copyWith(
      messages: [ChatMessage.humanText('Start'), ChatMessage.ai('Shared')],
    );
    await AiHistoryStore.upsertEntry(shared);
    await sync('a');
    await sync('b');
    await AiHistoryStore.renameEntry('concurrent', 'Edited on B');
    await AiHistoryStore.setArchived('concurrent', true);
    await AiHistoryStore.upsertEntry(shared.copyWith(updatedAt: 3, messages: [
      ...shared.messages,
      ChatMessage.humanText('B?'),
      ChatMessage.ai('B!'),
    ]));
    select('a');
    await AiHistoryStore.setPinned('concurrent', true);
    await AiHistoryStore.upsertEntry(shared.copyWith(updatedAt: 2, messages: [
      ...shared.messages,
      ChatMessage.humanText('A?'),
      ChatMessage.ai('A!'),
    ]));
    await sync('a');
    var uploads = 0;
    var applications = 0;
    await sync('b', uploaded: () => uploads++, applied: () => applications++);
    final merged = (await AiHistoryStore.readHistory()).single;
    expect(merged.messages.map((e) => e.contentAsString),
        unorderedEquals(['Start', 'Shared', 'A?', 'A!', 'B?', 'B!']));
    expect(merged.messageParents, {4: 1});
    expect(merged.displayTitle, 'Edited on B');
    expect(merged.archived && merged.pinned, isTrue);
    expect(merged.updatedAt, 3);
    await sync('a');
    expect(
        (await AiHistoryStore.readHistory()).single.toJson(), merged.toJson());
    await sync('b', uploaded: () => uploads++, applied: () => applications++);
    expect(
        (await AiHistoryStore.readHistory()).single.toJson(), merged.toJson());
    expect(uploads, 1);
    expect(applications, 1);
    await AiHistoryStore.renameEntry('concurrent', null);
    await AiHistoryStore.setArchived('concurrent', false);
    await sync('b');
    await sync('a');
    final reset = (await AiHistoryStore.readHistory()).single;
    expect(reset.customTitle, isNull);
    expect(reset.archived, isFalse);
    expect(reset.pinned, isTrue);
  });

  test('citations stay attached to their assistant messages across branches',
      () async {
    final citationA = BookEvidence(scope: 'chapter', citations: [
      BookCitation(
          number: 1,
          locator: 'epubcfi(/6/2)',
          digest: List.filled(64, 'a').join(),
          chapter: 'A',
          start: 4,
          end: 9),
    ]);
    final citationB = BookEvidence(scope: 'read', citations: [
      BookCitation(
          number: 1,
          locator: 'epubcfi(/6/4)',
          digest: List.filled(64, 'b').join(),
          chapter: 'B',
          start: 10,
          end: 14),
    ]);
    final shared = _entry('cited', 1).copyWith(messages: [
      ChatMessage.humanText('Start'),
      ChatMessage.ai('Shared'),
    ]);
    await AiHistoryStore.upsertEntry(shared);
    await sync('a');
    await sync('b');
    select('a');
    await AiHistoryStore.upsertEntry(shared.copyWith(updatedAt: 2, messages: [
      ...shared.messages,
      ChatMessage.humanText('A?'),
      ChatMessage.ai('A!')
    ], evidence: {
      3: citationA
    }, sentAt: {
      2: 1234
    }, usage: {
      3: const AiMessageUsage(
          inputTokens: 21, outputTokens: 5, cacheReadTokens: 4)
    }));
    select('b');
    await AiHistoryStore.upsertEntry(shared.copyWith(updatedAt: 3, messages: [
      ...shared.messages,
      ChatMessage.humanText('B?'),
      ChatMessage.ai('B!')
    ], evidence: {
      3: citationB
    }, sentAt: {
      2: 2345
    }, usage: {
      3: const AiMessageUsage(inputTokens: 18, outputTokens: 7)
    }));
    final window = ProviderContainer();
    addTearDown(window.dispose);
    await window.read(aiChatProvider.future);
    final history = window.read(aiHistoryProvider.notifier);
    await history.refresh();
    final chat = window.read(aiChatProvider.notifier)
      ..loadHistoryEntry(history.findById(shared.id)!);
    await sync('a');
    server.failUpload = true;
    await expectLater(sync('b'), throwsA(isA<SocketException>()));
    server.failUpload = false;
    await sync('b');
    final merged = (await AiHistoryStore.readHistory()).single;
    await history.refresh();
    expect(window.read(aiChatProvider).requireValue, merged.messages);
    final positions = <String, int>{
      for (var i = 0; i < merged.messages.length; i++)
        merged.messages[i].contentAsString: i,
    };
    expect(merged.evidence[positions['A!']]?.toJson(), citationA.toJson(),
        reason:
            '${merged.messages.map((m) => m.contentAsString)} ${merged.evidence}');
    expect(merged.evidence[positions['B!']]?.toJson(), citationB.toJson(),
        reason:
            '${merged.messages.map((m) => m.contentAsString)} ${merged.evidence}');
    expect(merged.sentAt[positions['A?']], 1234);
    expect(merged.sentAt[positions['B?']], 2345);
    expect(merged.usage[positions['A!']]?.inputTokens, 21);
    expect(merged.sentAt[positions['A?']], 1234);
    expect(merged.sentAt[positions['B?']], 2345);
    expect(merged.usage[positions['A!']]?.cacheReadTokens, 4);
    expect(merged.usage[positions['B!']]?.outputTokens, 7);
    expect(chat.usageForMessage(positions['B!']!)?.outputTokens, 7);
    expect(chat.usageForMessage(positions['A!']!)?.outputTokens, 5);
    final encoded = jsonEncode(server.payload('b'));
    expect(encoded, contains('epubcfi(/6/2)'));
    expect(encoded, contains('epubcfi(/6/4)'));
    expect(encoded, isNot(contains('source passage text')));
    await sync('a');
    await sync('b');
    expect(
      (await AiHistoryStore.readHistory())
          .single
          .evidence
          .map((key, value) => MapEntry(key, value.toJson())),
      merged.evidence.map((key, value) => MapEntry(key, value.toJson())),
    );
    final syncedBack = (await AiHistoryStore.readHistory()).single;
    expect(
      syncedBack.usage.map((key, value) => MapEntry(key, value.toJson())),
      merged.usage.map((key, value) => MapEntry(key, value.toJson())),
    );
  });

  test('legacy and malformed evidence cannot damage a history entry', () {
    final current = _entry('evidence-json', 5);
    final legacy = AiChatHistoryEntry.fromSyncJson(current.toJson());
    expect(legacy.evidence, isEmpty);
    final raw = current.toJson()
      ..['messages'] = [ChatMessage.humanText('q').toMap()]
      ..['evidence'] = {
        '0': {'scope': 'unknown', 'citations': []},
        '8': {}
      };
    expect(AiChatHistoryEntry.fromSyncJson(raw).evidence, isEmpty);
  });

  test('obsolete answer cache limit does not trim local or remote history',
      () async {
    await Prefs().prefs.setInt('maxAiCacheCount', 1);
    await AiHistoryStore.upsertEntry(_entry('old', 1));
    await sync('a');
    await AiHistoryStore.upsertEntry(_entry('new', 2));
    expect(await localIds(), ['new', 'old']);
    await sync('a');
    expect(server.payload('a')['tombstones'], isEmpty);
    expect(server.ids('a'), ['new', 'old']);
    expect(await localIds(), ['new', 'old']);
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
    final file = File('$testDocumentsPathOverride/ai_history.json');
    await file.delete();
    await sync('a');
    expect(await localIds(), ['keep']);
    await file.writeAsString('{broken');
    await stores['a']!.setKv('opt_ai_last_ids_json', '["keep","unknown"]');
    await sync('a');
    expect(await localIds(), ['keep']);
    expect(server.files[_path('a')], same(original));
    expect(server.payload('a')['tombstones'], isEmpty);
    final backup = Directory(testDocumentsPathOverride!)
        .listSync()
        .whereType<File>()
        .singleWhere((f) => f.path.contains('.corrupt.'));
    expect(await backup.readAsString(), '{broken');
  });

  test('damaged timestamps do not beat an intact snapshot or lose other edits',
      () async {
    await AiHistoryStore.upsertEntry(_entry('old', 1));
    await sync('a');
    final file = File('$testDocumentsPathOverride/ai_history.json');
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
