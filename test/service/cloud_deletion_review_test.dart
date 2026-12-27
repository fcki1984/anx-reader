import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/v2/deletion_review.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/cloud_shelf.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'review rejects changed tombstones, preserves decisions through reset and synchronizes the choice',
      () async {
    final (container, meter, _, web) = await openCloudShelf();
    Prefs().autoSync = false;
    final sync = container.read(syncProvider.notifier);
    sync.stopEventStream();
    final db = await DBHelper().database;
    final store = SyncMetaStore(accountScope: Prefs().syncAccountScope);
    addTearDown(store.close);
    final clock = HlcClock(nodeId: web.deviceId);
    var action = 0;
    final stamp = clock.tick();
    final now = DateTime.now().toUtc().toIso8601String();
    final books = [
      for (final id in ['a', 'b', 'c'])
        SyncBookRecord(
            bookKey: 'md5:${id * 32}',
            fileMd5: id * 32,
            title: id,
            author: 'author',
            coverPath: '',
            filePath: 'file/$id.epub',
            rating: 0,
            groupKey: 'group:root',
            createTimeIso: now,
            metaHlc: stamp,
            lastReadPosition: '',
            readingPercentage: 0.1,
            progressUpdateTimeIso: now,
            progressHlc: stamp,
            isDeleted: false,
            deleteHlc: stamp),
    ];
    Future<void> publish(List<SyncBookRecord> rows) async {
      await web.push(CloudPushRequest(
          idempotencyKey: 'review-action-${action++}', books: rows));
    }

    Future<SyncV2Report> cycle({SyncFailure? failure}) async {
      await sync.syncData(SyncDirection.both, null,
          trigger: SyncTrigger.manual);
      await sync.waitUntilSyncQueueIdleForTesting();
      final report = (await container.read(syncV2ReportProvider.future))!;
      expect(report.errors[SyncV2Module.library], failure,
          reason: sync.lastSyncError);
      return report;
    }

    Future<List<String>> local() async => [
          for (final row in await db.query('tb_books',
              where: 'is_deleted=0', orderBy: 'title'))
            row['title'] as String
        ];
    Future<List<String>> remote() async =>
        [for (final entry in await web.listBooks()) entry.record.title]..sort();
    SyncBookRecord remove(SyncBookRecord book, {bool explicit = false}) =>
        book.copyWith(
            isDeleted: true,
            deleteHlc: clock.tick(),
            deletedAtMs: DateTime.now().millisecondsSinceEpoch,
            explicitDelete: explicit);
    await publish(books);
    await cycle();
    expect(await local(), ['a', 'b', 'c']);
    await publish([remove(books[0]), remove(books[1])]);
    await cycle(failure: SyncFailure.conflict);
    final first = (await DeletionReview.load(store))!;
    expect(first.books, 2);
    expect(await local(), ['a', 'b', 'c']);
    await sync.chooseDeletion(first, keep: false);
    await publish([remove(books[0])]);
    await cycle(failure: SyncFailure.conflict);
    final next = (await DeletionReview.load(store))!;
    expect(next.digest, isNot(first.digest));
    await expectLater(sync.chooseDeletion(first, keep: false),
        throwsA(isA<DeletionReviewRequired>()));
    expect(await local(), ['a', 'b', 'c']);
    await sync.chooseDeletion(next, keep: true);
    final decision = await store.getKv('review_deletions_decision');
    expect(decision, isNotNull);
    expect(await sync.resetSyncV2Metadata(), isTrue);
    expect(await store.getKv('cloud_last_seq'), isNull);
    expect(await store.getKv('review_deletions_decision'), decision);
    expect((await DeletionReview.load(store))!.digest, next.digest);
    var pulled = false;
    meter.beforeRequest = (path) async {
      if (path == '/api/sync/pull') pulled = true;
      if (pulled && path == '/api/sync/push') {
        meter.beforeRequest = null;
        await publish([remove(books[1])]);
      }
    };
    await cycle(failure: SyncFailure.conflict);
    expect(meter.beforeRequest, isNull);
    expect(await remote(), ['c'],
        reason: 'A stale batch must not partially restore a');
    expect(await local(), ['a', 'b', 'c']);
    final refreshed = (await DeletionReview.load(store))!;
    expect(refreshed.digest, isNot(next.digest));
    await sync.chooseDeletion(refreshed, keep: true);
    await cycle();
    expect(await local(), ['a', 'b', 'c']);
    expect(await remote(), ['a', 'b', 'c'],
        reason: 'A confirmed keep must reach the other device');
    expect(await DeletionReview.load(store), isNull,
        reason: 'The completed review must disappear immediately');
    final active = await web.listBooks();
    for (final entry in active) {
      clock.observe(entry.record.maxHlc);
    }
    await publish([remove(books[0]), remove(books[1], explicit: true)]);
    await cycle(failure: SyncFailure.conflict);
    final last = (await DeletionReview.load(store))!;
    expect(last.titles, ['a']);
    await sync.chooseDeletion(last, keep: false);
    await cycle();
    expect(await local(), ['c']);
    expect(await remote(), ['c']);
    expect(await DeletionReview.load(store), isNull);
    final deleted = (await web.listBooks(includeDeleted: true))
        .where((e) => e.record.isDeleted);
    expect(deleted, hasLength(2));
    expect(deleted.every((item) => item.record.explicitDelete), isTrue);
    await cycle();
    expect(await local(), ['c']);
    expect(await DeletionReview.load(store), isNull);
    expect(meter.requests, isNotEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
