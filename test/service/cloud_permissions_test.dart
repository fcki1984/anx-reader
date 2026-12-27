import 'dart:async';
import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/cloud_shelf.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test('withdraw consent during pending history, comic and vector requests',
      () async {
    final (container, meter, device, web) = await openCloudShelf();
    final sync = container.read(syncProvider.notifier);
    Future<void> cycle() =>
        sync.syncData(SyncDirection.both, null, trigger: SyncTrigger.manual);
    Future<void> interrupt(String target, void Function() withdraw) async {
      meter.reset();
      final old = SyncClientFactory.currentClient!;
      final blocked = Completer<void>();
      final release = Completer<void>();
      meter.beforeRequest = (path) async {
        if (path != target) return;
        meter.beforeRequest = null;
        blocked.complete();
        await release.future;
      };
      final running = cycle();
      try {
        await blocked.future.timeout(const Duration(seconds: 10));
        withdraw();
      } finally {
        release.complete();
        await running;
      }
      expect(SyncClientFactory.currentClient, isNot(same(old)));
      expect(sync.isAuthRevoked, false);
    }

    final image = File('assets/images/bgimg/bg1.jpg').readAsBytesSync();
    await AiHistoryStore.upsertEntry(AiChatHistoryEntry.fromSyncJson({
      'id': 'private',
      'createdAt': 1,
      'updatedAt': 2,
      'completed': true,
      'messages': [
        {
          'type': 'human',
          'content': {
            'type': 'multi_modal',
            'parts': [
              {'type': 'text', 'content': 'private quote'},
              {'type': 'image', 'data': base64Encode(image)}
            ]
          }
        }
      ]
    }));
    await interrupt(
        '/api/sync/ai-history', () => Prefs().syncAiHistory = false);
    expect(meter.requests, isNot(contains('PUT /api/sync/ai-history')));
    expect((await web.getAiHistory())['conversations'], isEmpty);
    expect((await AiHistoryStore.readHistory()).single.id, 'private');
    expect(SyncDirtyTracker.instance.isAiHistoryDirty, true);

    final comic = utf8.encode('synthetic private CBZ');
    final digest = md5.convert(comic).toString();
    final now = DateTime.now().toUtc().toIso8601String();
    await File(getBasePath('file/private.cbz')).writeAsBytes(comic);
    await (await DBHelper().database).insert('tb_books', {
      'title': 'Private comic',
      'cover_path': '',
      'file_path': 'file/private.cbz',
      'last_read_position': '',
      'reading_percentage': 0.1,
      'author': 'fixture',
      'is_deleted': 0,
      'description': '',
      'rating': 4.0,
      'group_id': 0,
      'file_md5': digest,
      'create_time': now,
      'update_time': now,
    });
    final before = SyncClientFactory.currentClient;
    Prefs().syncComicFiles = true;
    expect(SyncClientFactory.currentClient, same(before));
    await interrupt('/api/blobs/check', () {
      Prefs().syncComicFiles = false;
      Prefs().syncComicFiles = true;
    });
    expect(
        meter.requests.where((r) => r.startsWith('PUT /api/blobs/')), isEmpty);
    expect((await web.lookupBook('md5:$digest'))!.blob.hasFile, false);
    Prefs().syncAiHistory = true;
    await cycle();
    expect((await web.lookupBook('md5:$digest'))!.blob.hasFile, true);
    final stored = await AiHistoryStore.hydrateEntry(
        (await AiHistoryStore.readHistory()).single);
    final part = chatImageParts(stored.messages.single).single;
    final remote = (await web.getAiHistory())['conversations'].single;
    expect(
        remote['messages'].single['content']['parts'].last['data'], part.data);

    await VectorSettings.enable(true);
    await VectorSettings.setFlag('upload', true);
    final check = Completer<bool>();
    final vectors =
        VectorCloud(VectorSettings.client(), allowed: (_) => check.future);
    final publishing = vectors.publish(
        CloudIndex.forBook(digest, LocalModel.bge, 4), Uint8List(4));
    await VectorSettings.setFlag('upload', false);
    check.complete(true);
    await expectLater(publishing, throwsStateError);
    expect(await web.listAssets('vector'), isEmpty);
    for (final revoke in [
      () => VectorSettings.setFlag('download', false),
      () => VectorSettings.enable(false),
      () => ReadingData.roles.enable(ReadingData.account!, false),
      () =>
          PreferenceAccess.current().setEnabled(PreferenceGroup.reading, false),
    ]) {
      final old = SyncClientFactory.currentClient!;
      await revoke();
      await expectLater(old.status(), throwsStateError);
    }

    // File and chat permissions do not revoke this device. The independent
    // stream must still pick up the next remote change.
    final streams = meter.streamConnections;
    await webMoveByKey(web, 'md5:$digest', 52);
    await waitForSync(() async =>
        (await bookDao.selectBookById(1)).readingPercentage == 0.52);
    await sync.waitUntilSyncQueueIdleForTesting();
    expect(meter.streamConnections, streams);
    final lastReport = await container.read(syncV2ReportProvider.future);
    expect(lastReport?.success, true);
    SyncDirtyTracker.instance.markCoreDirty(bookId: 1);
    await web.revokeDevice(device.deviceId);
    // Let the server close the existing stream on its next event. Reconnecting
    // with the revoked token must signal loss of access, without applying it.
    await webMoveByKey(web, 'md5:$digest', 73);
    await waitForSync(() async => container.read(cloudAuthRevokedProvider));
    expect(meter.streamConnections, greaterThan(streams));
    expect((await bookDao.selectBookById(1)).readingPercentage, 0.52);
    meter.reset();
    await sync.syncData(SyncDirection.both, null, bypassCooldown: true);
    expect(meter.requests, isEmpty);
    expect(await sync.shouldSync(), false);
    expect(SyncDirtyTracker.instance.isCoreDirty, true);
    expect((await container.read(syncV2ReportProvider.future))?.success, true);
    expect(Prefs().syncAccountScope, LibraryWorkspace.identity(device.config));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
