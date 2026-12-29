import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/sync_change_monitor.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';

import '../support/cloud_shelf.dart';

String _md5(int i) => md5.convert(utf8.encode('anx edition $i')).toString();

Future<void> _seed() async {
  final db = await DBHelper().database;
  final now = DateTime.now().toUtc().toIso8601String();
  final batch = db.batch();
  for (var i = 0; i < 250; i++) {
    await File(getBasePath('file/$i.epub')).writeAsString('anx edition $i');
    await File(getBasePath('cover/$i.png')).writeAsString('cover $i');
    batch.insert('tb_books', {
      'title': '书库日用样本 第 $i 册',
      'cover_path': 'cover/$i.png',
      'file_path': 'file/$i.epub',
      'last_read_position': 'epubcfi(/6/2!/4/2/1:0)',
      'reading_percentage': 0.1,
      'author': '作者 $i',
      'is_deleted': 0,
      // Progress traffic must be independent of the size of the synopsis.
      'description': '这段简介只应该随书目传输。' * 100,
      'rating': 4.0,
      'group_id': 0,
      'file_md5': _md5(i),
      'create_time': now,
      'update_time': now,
    });
  }
  await batch.commit(noResult: true);
  await File(getBasePath('bgimg/page.png')).writeAsString('background');
  await File(getBasePath('font/serif.ttf')).writeAsString('font');
  await AiHistoryStore.upsertEntry(AiChatHistoryEntry(
    id: 'daily',
    serviceId: 'offline',
    model: 'test',
    createdAt: 1,
    updatedAt: 2,
    completed: true,
    messages: [
      ChatMessage.humanText('日常对话，不能跟进度一起重传。' * 120),
      ChatMessage.ai('已保存。'),
    ],
  ));
}

Future<void> _move(int i, int percent) async {
  expect(
      await bookDao.updateReadingProgress(
        bookId: i + 1,
        lastReadPosition: 'epubcfi(/6/$percent!/4/6/1:12)',
        readingPercentage: percent / 100,
        updateTime: DateTime.now(),
        expectedFilePath: 'file/$i.epub',
        expectedMd5: _md5(i),
      ),
      true);
}

Future<void> _webMove(CloudSyncClient web, int i, int percent) =>
    webMoveByKey(web, 'md5:${_md5(i)}', percent);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test('250 books with files, covers, chats, reading data and preferences',
      () async {
    final (container, meter, client, web) = await openCloudShelf();
    final sync = container.read(syncProvider.notifier);
    Prefs().syncGeneralSettings = true;
    await ReadingData.memories.enable(ReadingData.account!, true);
    expect(ReadingData.enabled, containsAll(ReadingData.values));
    expect(Prefs().syncAiHistory, true);
    await _seed();

    Future<SyncV2Report> cycle(String label,
        {bool success = true, SyncTrigger trigger = SyncTrigger.auto}) async {
      await sync.waitUntilSyncQueueIdleForTesting();
      client.resetTrafficMetrics();
      meter.reset();
      final timer = Stopwatch()..start();
      await sync.syncData(SyncDirection.both, null,
          bypassCooldown: true, trigger: trigger);
      await sync.waitUntilSyncQueueIdleForTesting();
      if (container.exists(syncStatusProvider)) {
        await container.read(syncStatusProvider.future);
      }
      timer.stop();
      final report = (await container.read(syncV2ReportProvider.future))!;
      // ignore: avoid_print
      print('[$label] ${timer.elapsedMilliseconds}ms '
          'requests=${client.requestCount} HTTP=${meter.sent + meter.received}B '
          '(sent=${meter.sent}B recv=${meter.received}B) '
          'SSE=${meter.events}B JSON=${client.totalBytes}B '
          'errors=${report.errors} '
          '${meter.requests.length > 40 ? meter.requests.length : meter.requests}');
      expect(report.success, success, reason: sync.lastSyncError);
      if (success) expect(meter.requests, isNotEmpty);
      return report;
    }

    final initial = await cycle('bootstrap');
    expect(initial.uploaded, contains(SyncV2Module.aiHistory));
    expect(initial.uploaded, contains(SyncV2Module.files));
    expect(initial.uploaded, contains(SyncV2Module.settings));
    for (final kind in ReadingData.values) {
      expect(initial.modules[kind.module], SyncV2Status.completed);
    }
    final library = await web.listBooks();
    expect(library, hasLength(250));
    expect(library.every((e) => e.blob.hasFile && e.blob.hasCover), true);
    expect(await web.listAssets('font'), hasLength(1));
    expect(await web.listAssets('bgimg'), hasLength(1));
    expect((await web.getAiHistory())['conversations'], hasLength(1));
    await cycle('settle file receipts');
    await cycle('warm idle');
    final before = (await web.lookupBook('md5:${_md5(123)}'))!.record;
    final initialSeq = (await web.status()).latestSeq;
    // Keep the shelf's live file status in the measurement, including
    // requests triggered by invalidation after syncData has returned.
    final shelf = container.listen(syncStatusProvider, (_, __) {});
    final directory = await container.read(syncStatusProvider.future);
    expect(directory.both, hasLength(250));
    // Opening another book syncs the visit without rewriting the location.
    // It must not compete with a remote page or defeat the next compact turn.
    final opened = await bookDao.selectBookById(125);
    expect(await bookDao.recordReadingOpen(opened, DateTime.now()), isTrue);
    expect(SyncDirtyTracker.instance.isCoreDirty, isTrue);
    final oldVersion = (await web.lookupBook('md5:${_md5(124)}'))!.record;
    await cycle('passive EPUB open');
    expect((await web.status()).latestSeq, initialSeq + 1);
    final visit = (await web.lookupBook('md5:${_md5(124)}'))!.record;
    expect(visit.progressHlc, oldVersion.progressHlc);
    expect(visit.progressUpdateTimeIso, oldVersion.progressUpdateTimeIso);
    expect(visit.lastReadAtIso, opened.lastReadAt!.toUtc().toIso8601String());
    expect(visit.progressEquals(oldVersion), isTrue);
    expect(meter.requests, ['POST /api/sync/progress']);

    // The final position can equal the server's even after real reading.
    // The activity survives without advancing the progress version.
    expect(await bookDao.recordReadingOpen(opened, DateTime.now()), isTrue);
    await _move(124, 48);
    final returnedAt = DateTime.now();
    expect(
        await bookDao.updateReadingProgress(
          bookId: opened.id,
          expectedFilePath: opened.filePath,
          expectedMd5: opened.md5,
          lastReadPosition: opened.lastReadPosition,
          readingPercentage: opened.readingPercentage,
          updateTime: returnedAt,
        ),
        isTrue);
    await cycle('same book turned away and back');
    final returned = (await web.lookupBook('md5:${_md5(124)}'))!.record;
    expect(returned.progressHlc, visit.progressHlc);
    expect(returned.progressUpdateTimeIso, visit.progressUpdateTimeIso);
    expect(returned.lastReadAtIso, returnedAt.toUtc().toIso8601String());
    final returnedLocal = await bookDao.selectBookById(125);
    expect(returnedLocal.lastReadAt?.toUtc(), returnedAt.toUtc());
    expect(returnedLocal.updateTime.toUtc().toIso8601String(),
        visit.progressUpdateTimeIso);
    expect(meter.requests, ['POST /api/sync/progress']);
    expect(await bookDao.recordReadingOpen(opened, DateTime.now()), isTrue);
    await _move(123, 64);
    final sending = Stopwatch()..start();
    final progress = await cycle('one local progress');
    expect(sending.elapsedMilliseconds, lessThan(1000));
    expect(progress.uploaded, {SyncV2Module.library});
    expect(meter.requests, hasLength(client.requestCount));
    expect(client.requestCount, lessThanOrEqualTo(2));
    expect(meter.sent + meter.received, lessThan(2048));
    expect(meter.sent + meter.received + meter.events, lessThan(2048));
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.64);

    // A delayed request with the original base cannot undo this newer
    // position, even when both requests came from the same device.
    expect(
        await client.exchangeProgress(
          since: initialSeq,
          base: before.progressHlc,
          update: before.copyWith(
              lastReadPosition: 'stale', readingPercentage: 0.12),
        ),
        isNull);
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.64);

    // A real SSE callback drives the second leg through the same provider.
    expect(meter.streamConnections, greaterThan(0));
    meter.reset();
    client.resetTrafficMetrics();
    final live = Stopwatch()..start();
    await _webMove(web, 123, 32);
    await waitForSync(() async =>
        (await bookDao.selectBookById(124)).readingPercentage == 0.32);
    await sync.waitUntilSyncQueueIdleForTesting();
    await container.read(syncStatusProvider.future);
    // ignore: avoid_print
    print('[SSE remote progress] ${live.elapsedMilliseconds}ms '
        'requests=${client.requestCount} HTTP=${meter.sent + meter.received}B '
        'SSE=${meter.events}B JSON=${client.totalBytes}B ${meter.requests}');
    expect(meter.events, greaterThan(0));
    expect(meter.requests, ['POST /api/sync/progress']);
    expect(meter.sent + meter.received + meter.events, lessThan(2048));
    expect(live.elapsedMilliseconds, lessThan(1000));
    final jump = sync.lastCloudResult!.progressNotices.single;
    expect(jump.previousPercentage, 0.64);
    expect(jump.syncedPercentage, 0.32);

    // Stay on the same connection. Fail after a successful server commit.
    await _move(123, 15);
    meter.dropNextReply = true;
    final lost = await cycle('lost response', success: false);
    expect(lost.errors[SyncV2Module.library], SyncFailure.network);
    expect(meter.requests, ['POST /api/sync/progress']);
    expect(meter.sent + meter.received + meter.events, lessThan(2048));
    expect(await container.read(syncStatusProvider.future), same(directory));
    final committed = (await web.status()).latestSeq;
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.15);
    await cycle('replay after lost response');
    expect(meter.requests, ['POST /api/sync/progress']);
    expect(meter.sent + meter.received + meter.events, lessThan(2048));
    expect((await web.status()).latestSeq, committed);

    // The test controls this window, so keep the SSE debounce out of it.
    sync.stopEventStream();
    await _webMove(web, 123, 19);
    await _move(123, 27);
    final racedAt = (await bookDao.selectBookById(124)).lastReadAt!.toUtc();
    await cycle('both devices changed the same position');
    final raced = (await web.lookupBook('md5:${_md5(123)}'))!.record;
    expect(raced.readingPercentage, 0.19);
    expect(raced.lastReadAtIso, racedAt.toIso8601String());
    expect((await bookDao.selectBookById(124)).lastReadAt?.toUtc(), racedAt);
    final conflict = sync.lastCloudResult!.progressNotices.single;
    expect(conflict.previousPercentage, 0.27);
    expect(conflict.syncedPercentage, 0.19);
    await _move(123, 27);
    await cycle('intentional return after review');
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.27);

    // A delayed response must not erase a later local page turn.
    await _move(123, 36);
    meter.beforeRequest = (path) async {
      if (path == '/api/sync/progress') {
        meter.beforeRequest = null;
        await _move(123, 37);
        await _move(123, 38);
      }
    };
    await cycle('local page turn during send');
    expect(meter.beforeRequest, isNull);
    expect(meter.requests, List.filled(2, 'POST /api/sync/progress'));
    expect(meter.sent + meter.received + meter.events, lessThan(2 * 2048));
    expect(await container.read(syncStatusProvider.future), same(directory));
    expect((await bookDao.selectBookById(124)).readingPercentage, 0.38);
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.38);
    await cycle('settle concurrent edit');
    expect(meter.requests, ['POST /api/sync/progress']);

    // A failed follow-up cannot turn a newer local page into an
    // acknowledged one. Replaying only the outstanding turn must suffice.
    await _move(123, 39);
    var turns = 0;
    meter.beforeRequest = (path) async {
      if (path != '/api/sync/progress') return;
      if (++turns == 1) {
        await _move(123, 40);
      } else {
        meter.beforeRequest = null;
        meter.abortNextRequest = true;
      }
    };
    final interrupted = await cycle('interrupt next turn', success: false);
    expect(interrupted.errors[SyncV2Module.library], SyncFailure.network);
    expect(turns, 2);
    expect(meter.requests, List.filled(2, 'POST /api/sync/progress'));
    expect(await container.read(syncStatusProvider.future), same(directory));
    expect((await bookDao.selectBookById(124)).readingPercentage, 0.40);
    expect(SyncDirtyTracker.instance.changedBooks, contains(124));
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.39);
    await cycle('retry only the outstanding turn');
    expect(meter.requests, ['POST /api/sync/progress']);
    expect(meter.sent + meter.received + meter.events, lessThan(2048));
    expect(SyncDirtyTracker.instance.changedBooks, isEmpty);
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.40);

    // A single lost HTTP request need not break the event socket. Nothing
    // else changes on either device and there is no remote event to replay.
    final streams = meter.streamConnections;
    await _move(123, 43);
    meter.abortNextRequest = true;
    final transient =
        await cycle('one HTTP failure, SSE intact', success: false);
    expect(transient.errors[SyncV2Module.library], SyncFailure.network);
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.40);
    meter.reset();
    await waitForSync(() async =>
        (await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage ==
        0.43);
    await sync.waitUntilSyncQueueIdleForTesting();
    expect(meter.streamConnections, streams);
    // ignore: avoid_print
    print('[automatic retry, same SSE] ${meter.requests} '
        'wire=${meter.sent + meter.received + meter.events}B');
    expect(meter.requests, ['POST /api/sync/progress']);
    expect(meter.sent + meter.received + meter.events, lessThan(2048));
    expect(SyncDirtyTracker.instance.changedBooks, isEmpty);
    expect(
        (await container.read(syncV2ReportProvider.future))!.success, isTrue);

    // Backgrounding or disabling automatic sync must cancel a scheduled retry.
    await _move(123, 44);
    meter.abortNextRequest = true;
    await cycle('pause during retry delay', success: false);
    sync.stopEventStream();
    meter.reset();
    await Future<void>.delayed(const Duration(milliseconds: 2200));
    expect(meter.requests, isEmpty);
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.43);
    expect(SyncDirtyTracker.instance.changedBooks, contains(124));
    final binding = TestWidgetsFlutterBinding.instance;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await cycle('final flush after pause');
    await sync.startEventStream();
    expect(meter.streamConnections, streams);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    Prefs().autoSync = false;
    await sync.startEventStream();
    expect(meter.streamConnections, streams);
    Prefs().autoSync = true;
    await sync.startEventStream();
    await cycle('user resumes after pause');
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.44);
    await waitForSync(() async => meter.streamConnections > streams);

    // With no new cloud events, reconnect alone must flush offline edits.
    final beforeDisconnect = await container.read(syncStatusProvider.future);
    expect(beforeDisconnect.both, hasLength(250));
    meter.offline = true;
    meter.disconnect();
    await _move(123, 41);
    await cycle('offline', success: false);
    expect(await container.read(syncStatusProvider.future),
        same(beforeDisconnect));
    expect((await bookDao.selectBookById(124)).readingPercentage, 0.41);
    meter.offline = false;
    await waitForSync(() async =>
        (await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage ==
        0.41);
    await sync.waitUntilSyncQueueIdleForTesting();
    // ignore: avoid_print
    print(
        '[reconnected] SSE connections=${meter.streamConnections} progress=0.41');

    shelf.close();

    // A background-only change must be visible even when no preference changed.
    sync.stopEventStream();
    await web.uploadAsset('bgimg', 'new.png', Uint8List.fromList([11, 22, 33]));
    await cycle('other device uploaded a background');
    expect(
        await File(getBasePath('bgimg/new.png')).readAsBytes(), [11, 22, 33]);

    // A mixed log falls back to push/pull. A stale local incarnation
    // must not replace the peer position simply because its clock is fast.
    sync.stopEventStream();
    await _move(123, 46);
    await _webMove(web, 123, 31);
    await web.uploadAsset('bgimg', 'third.png', Uint8List.fromList([44, 55]));
    await cycle('mixed log with conflicting progress');
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.31);
    final mixed = sync.lastCloudResult!.progressNotices.single;
    expect(mixed.previousPercentage, 0.46);
    expect(mixed.syncedPercentage, 0.31);
    expect(await File(getBasePath('bgimg/third.png')).readAsBytes(), [44, 55]);

    // While applying the peer's update, another local page turn commits.
    // Interrupt its follow-up POST before any bytes reach the server.
    sync.stopEventStream();
    await _webMove(web, 42, 33);
    var turned = false;
    meter.beforeRequest = (path) async {
      if (!turned && path == '/api/sync/pull') {
        turned = true;
        await _move(123, 52);
      } else if (turned && path == '/api/sync/push') {
        meter.beforeRequest = null;
        meter.abortNextRequest = true;
      }
    };
    await cycle('abort live turn before follow-up push',
        trigger: SyncTrigger.manual, success: false);
    expect(meter.beforeRequest, isNull);
    expect((await bookDao.selectBookById(124)).readingPercentage, 0.52);
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.31);
    await sync.closeSyncV2StoreForTesting();
    await DBHelper.close();
    SyncDirtyTracker.instance.resetForTesting();
    SyncChangeMonitor.instance.resetForTesting();
    await cycle('cold recovery of unacknowledged live turn');
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.52);
    expect((await bookDao.selectBookById(43)).readingPercentage, 0.33);

    // A peer can also change the same page just before this follow-up.
    sync.stopEventStream();
    await _webMove(web, 42, 34);
    turned = false;
    meter.beforeRequest = (path) async {
      if (!turned && path == '/api/sync/pull') {
        turned = true;
        await _move(123, 58);
      } else if (turned && path == '/api/sync/push') {
        meter.beforeRequest = null;
        await _webMove(web, 123, 43);
      }
    };
    await cycle('peer update before follow-up push',
        trigger: SyncTrigger.manual);
    expect(meter.beforeRequest, isNull);
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.43);
    final late = sync.lastCloudResult!.progressNotices.single;
    expect(late.previousPercentage, 0.58);
    expect(late.syncedPercentage, 0.43);

    // A cold push can include a fast offline clock. The receipt corrects
    // both timestamps and must allow a new open after the clock is fixed.
    sync.stopEventStream();
    final fast = DateTime.now().add(const Duration(days: 1));
    expect(await bookDao.recordReadingOpen(opened, fast), isTrue);
    final skewedTurn = await bookDao.selectBookById(126);
    expect(
        await bookDao.updateReadingProgress(
          bookId: skewedTurn.id,
          expectedFilePath: skewedTurn.filePath,
          expectedMd5: skewedTurn.md5,
          lastReadPosition: 'epubcfi(/6/50!/4/6/1:12)',
          readingPercentage: 0.5,
          updateTime: fast,
        ),
        isTrue);
    await sync.closeSyncV2StoreForTesting();
    await DBHelper.close();
    SyncDirtyTracker.instance.resetForTesting();
    SyncChangeMonitor.instance.resetForTesting();
    await cycle('cold recovery with a fast offline clock');
    expect(meter.requests, contains('POST /api/sync/push'));
    for (final i in [124, 125]) {
      final cloud = (await web.lookupBook('md5:${_md5(i)}'))!.record;
      final local = await bookDao.selectBookById(i + 1);
      expect(local.lastReadAt?.toUtc().toIso8601String(), cloud.lastReadAtIso);
      expect(local.lastReadAt!.isBefore(fast), isTrue);
      if (i == 125) {
        expect(local.updateTime.toUtc().toIso8601String(),
            cloud.progressUpdateTimeIso);
      }
      expect(await bookDao.recordReadingOpen(local, DateTime.now()), isTrue);
    }
    await cycle('new opens after correcting the clock');
    for (final i in [124, 125]) {
      final cloud = (await web.lookupBook('md5:${_md5(i)}'))!.record;
      final local = await bookDao.selectBookById(i + 1);
      expect(local.lastReadAt?.toUtc().toIso8601String(), cloud.lastReadAtIso);
      expect(local.lastReadAt!.isBefore(fast), isTrue);
    }

    final db = await DBHelper().database;
    final path = db.path;
    await sync.closeSyncV2StoreForTesting();
    await DBHelper.close();
    SyncDirtyTracker.instance.resetForTesting();
    SyncChangeMonitor.instance.resetForTesting();
    final writer = await Process.start(
        'dart', ['test/support/cloud_committed_writer.dart', path]);
    final errors = writer.stderr.transform(utf8.decoder).join();
    try {
      final ready = await writer.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first;
      expect(ready, 'committed');
    } finally {
      writer.kill(ProcessSignal.sigkill);
      expect(await writer.exitCode, isNot(0), reason: await errors);
    }
    expect((await bookDao.selectBookById(124)).readingPercentage, 0.18);
    await cycle('SIGKILL after SQLite commit, then reopen');
    expect((await web.lookupBook('md5:${_md5(123)}'))!.record.readingPercentage,
        0.18);
    await cycle('reopen retry');
    final times = await web.pull(since: committed);
    expect(
        times.readingTimeCounters
            .where((c) => c.bookKey == 'md5:${_md5(123)}')
            .map((c) => c.seconds),
        [37]);

    // Uploading a missing comic requires the explicit file permission.
    final active = await DBHelper().database;
    final sample = Map<String, Object?>.of(
        (await active.query('tb_books', where: 'id=1')).single)
      ..remove('id');
    final comic = utf8.encode('synthetic CBZ payload');
    final digest = md5.convert(comic).toString();
    final key = 'md5:$digest';
    sample.addAll({
      'title': '缺原件漫画',
      'file_path': 'file/late.cbz',
      'cover_path': '',
      'file_md5': digest
    });
    final id = await active.insert('tb_books', sample);
    Prefs().syncComicFiles = false;
    await cycle('catalogue only comic');
    expect((await web.lookupBook(key))!.blob.hasFile, false);
    await File(getBasePath('file/late.cbz')).writeAsBytes(comic);
    SyncDirtyTracker.instance.markCoreDirty(bookId: id);
    await cycle('comic transfer off');
    expect((await web.lookupBook(key))!.blob.hasFile, false);
    Prefs().syncComicFiles = true;
    // A different device updates a book after our pull, just before a
    // file upload acknowledges a later sequence number.
    sync.stopEventStream();
    meter.beforeRequest = (path) async {
      if (path.startsWith('/api/blobs/') && path != '/api/blobs/check') {
        meter.beforeRequest = null;
        await _webMove(web, 42, 71);
      }
    };
    await cycle('comic enabled, peer changed progress during file upload');
    expect(meter.beforeRequest, isNull);
    expect((await web.lookupBook(key))!.blob.fileSha256,
        sha256.convert(comic).toString());
    await cycle('recover the peer change between file receipts');
    expect((await bookDao.selectBookById(43)).readingPercentage, 0.71);
    expect((await web.listBooks()).where((e) => e.record.bookKey == key),
        hasLength(1));
  }, timeout: const Timeout(Duration(minutes: 6)));
}
