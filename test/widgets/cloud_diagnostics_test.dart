import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/bookshelf/sync_diagnostics_sheet.dart';
import 'package:anx_reader/widgets/bookshelf/sync_local_changes.dart';
import 'package:anx_reader/widgets/bookshelf/sync_report_view.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/cloud_shelf.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  testWidgets(
      '31 manual reports, actual preference conflict, offline reset, retry and clear history',
      (tester) async {
    final (container, meter, _, web) = (await tester.runAsync(openCloudShelf))!;
    final sync = container.read(syncProvider.notifier);
    Prefs().autoSync = false;
    Prefs().syncCompletedToast = false;
    sync.stopEventStream();
    final store = SyncMetaStore(accountScope: Prefs().syncAccountScope);
    addTearDown(store.close);
    final peerStore = SyncMetaStore(accountScope: 'unrelated');
    addTearDown(peerStore.close);
    Future<SyncV2Report> cycle() async {
      await sync.syncData(SyncDirection.both, null,
          trigger: SyncTrigger.manual);
      await sync.waitUntilSyncQueueIdleForTesting();
      final report = await container.read(syncV2ReportProvider.future);
      return report!;
    }

    const source = 'sample book';
    final digest = md5.convert(utf8.encode(source)).toString();
    final key = 'md5:$digest';
    Future<ThoughtVersions> remoteSort() async {
      final result = await web.getPreferenceGroup('group_shelf');
      return ThoughtVersions.fromJson(
          result['payload']['entries']['sortField']);
    }

    final failed = (await tester.runAsync(() async {
      final db = await DBHelper().database;
      await File(getBasePath('file/a.epub')).writeAsString(source);
      final now = DateTime.now().toUtc().toIso8601String();
      await db.insert('tb_books', {
        'title': 'Offline book',
        'author': 'Author',
        'description': '',
        'cover_path': '',
        'file_path': 'file/a.epub',
        'file_md5': digest,
        'last_read_position': 'p1',
        'reading_percentage': 0.1,
        'is_deleted': 0,
        'rating': 0.0,
        'group_id': 0,
        'create_time': now,
        'update_time': now
      });
      await Prefs().prefs.setString('sortField', 'title');
      final reports = <DateTime>[];
      for (var i = 0; i < 31; i++) {
        final report = await cycle();
        expect(report.success, isTrue,
            reason: '${report.errors} ${sync.lastSyncError}');
        reports.add(report.completedAt);
      }
      final history = await SyncV2Report.history(store);
      expect(history.map((r) => r.completedAt), reports.reversed.take(30));
      expect((await SyncV2Report.load(store))!.completedAt, reports.last);
      await history.first.save(peerStore);
      expect(await store.getKv('preference.sent.shelf'), isNotNull);
      final original = await remoteSort();
      final clock = HlcClock(nodeId: web.deviceId)
        ..observe(original.ordered.first);
      final other = original.write(clock.tick(), jsonEncode('author'));
      await web.putPreferenceGroup(
          'group_shelf',
          {
            'version': 1,
            'device': web.deviceId,
            'names': {web.deviceId: 'Other'},
            'entries': {'sortField': other.toJson()},
          },
          clock.current.encode());
      await Prefs().prefs.setString('sortField', 'progress');
      await cycle();
      final issue = (await sync.pendingPreferences())
          .singleWhere((i) => i.field == 'sortField');
      expect(issue.options, hasLength(2));
      await PreferenceAccess.current().setEnabled(PreferenceGroup.shelf, false);
      await expectLater(issue.resolve(0), throwsStateError);
      await PreferenceAccess.current().setEnabled(PreferenceGroup.shelf, true);
      expect(Prefs().prefs.getString('sortField'), 'progress');
      await peerStore.setKv('cloud_last_seq', '123');
      for (int i = 1; i <= 101; i++) {
        await store.appendLog(level: 'info', summary: 'debug-$i');
      }
      await peerStore.appendLog(level: 'info', summary: 'another-account');
      expect(await sync.listSyncLogs(limit: 150), hasLength(100));
      expect((await sync.listSyncLogs(limit: 40)).last.summary, 'debug-62');
      meter.offline = true;
      meter.disconnect();
      expect(
          await bookDao.updateReadingProgress(
              bookId: 1,
              lastReadPosition: 'p86',
              readingPercentage: 0.86,
              updateTime: DateTime.now().toUtc(),
              expectedFilePath: 'file/a.epub',
              expectedMd5: digest),
          isTrue);
      SyncDirtyTracker.instance.markCoreDirty(bookId: 1);
      final report = await cycle();
      expect(report.errors[SyncV2Module.library], SyncFailure.network);
      expect(container.read(syncLocalChangesProvider),
          contains(SyncV2Module.library));
      expect((await web.lookupBook(key))!.record.readingPercentage, 0.1);
      return report;
    }))!;
    debugPrint('31 reports, conflict and offline edit recorded');
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Future<void> show(Widget body) async {
      await tester.pumpWidget(UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
              navigatorKey: navigatorKey,
              locale: const Locale('zh', 'CN'),
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              home: Scaffold(body: body))));
      await tester.pump();
      await tester.pump();
    }

    Future<void> wait(Finder finder) async {
      for (var i = 0; i < 300 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(finder, findsWidgets);
      await tester.pumpAndSettle();
    }

    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pump(const Duration(milliseconds: 400));
    }

    await show(Consumer(
        builder: (context, ref, _) => TextButton(
            onPressed: () => showSyncDiagnosticsSheet(context, ref),
            child: const Text('diagnostics'))));
    await wait(find.text('diagnostics'));
    AnxToast.init(tester.element(find.text('diagnostics')));
    await tester.pump();
    final t = L10n.of(tester.element(find.text('diagnostics')));
    await tap(find.text('diagnostics'));
    await wait(find.text(t.cloudDevicesUnavailable));
    await tester.scrollUntilVisible(find.text('debug-101'), 110,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    expect(find.text('debug-101'), findsOneWidget);
    expect(find.text('another-account'), findsNothing);
    tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .jumpTo(0);
    await tester.pumpAndSettle();
    debugPrint('showed offline status and most recent diagnostic log');
    final reset = find.text(t.syncV2ResetMetadata);
    await tap(reset);
    await tap(find.text(t.commonCancel));
    await tester.pumpAndSettle();
    expect(
        await tester.runAsync(() => store.getKv('cloud_last_seq')), isNotNull);
    await tap(reset);
    debugPrint('cancelled reset');
    await tap(find.widgetWithText(FilledButton, t.syncV2ResetMetadata));
    await wait(find.text(t.commonSuccess));
    debugPrint('confirmed reset');
    await tester.pump(const Duration(seconds: 3));
    await tester.runAsync(() async {
      expect(await store.getKv('cloud_last_seq'), isNull);
      expect(await store.getKv('preference.sent.shelf'), isNull);
      expect(await peerStore.getKv('cloud_last_seq'), '123');
      expect(await store.getKv('cloud_binding'), isNotNull);
      expect(
          (await sync.pendingPreferences())
              .where((i) => i.field == 'sortField'),
          hasLength(1));
      expect((await bookDao.selectBookById(1)).readingPercentage, 0.86);
      expect(SyncDirtyTracker.instance.changedBooks, contains(1));
    });
    debugPrint('checked scoped metadata and pending changes');
    navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    await show(Consumer(
        builder: (context, ref, _) => SingleChildScrollView(
            child: SyncReportView(
                report: failed, onRetry: () => requestManualSync(ref)))));
    await wait(find.text(t.syncV2ErrorNetwork));
    meter.offline = false;
    debugPrint('retrying a network failure');
    await tap(find.text(t.syncV2Retry));
    for (var i = 0; i < 500 && sync.busyWithLibrary; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    debugPrint('checked queue');
    expect(sync.busyWithLibrary, isFalse);
    Future<void> checkRetry() async {
      expectSync((await web.lookupBook(key))!.record.readingPercentage, 0.86);
      debugPrint('remote progress confirmed');
      final current = (await SyncV2Report.load(store))!;
      expectSync(current.success, isTrue,
          reason: '${current.errors} ${sync.lastSyncError}');
      expectSync(current.trigger, SyncTrigger.manual);
      expectSync(SyncDirtyTracker.instance.changedBooks, isEmpty);
      final issue = (await sync.pendingPreferences())
          .singleWhere((i) => i.field == 'sortField');
      debugPrint('resolving sort preference');
      await issue
          .resolve(issue.options.indexWhere((s) => s.endsWith('author')));
      expectSync(Prefs().prefs.getString('sortField'), 'author');
      debugPrint('sending resolved preference');
      await cycle();
      expectSync((await remoteSort()).visible, jsonEncode('author'));
      expectSync((await remoteSort()).pending, isFalse);
    }

    // The retry button starts network and SQLite work in the widget test
    // zone. Keep pumping its callbacks while checking the durable receipts.
    var done = false;
    final checked = checkRetry().whenComplete(() => done = true);
    for (var i = 0; i < 1000 && !done; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(done, isTrue);
    await checked;
    debugPrint('confirmed both records and preference resolution');
    await show(const SingleChildScrollView(child: SyncHistoryView()));
    await wait(find.text(t.syncV2Clear));
    expect(find.byType(ExpansionTile), findsNWidgets(30));
    await tap(find.text(t.syncV2Clear));
    await tap(find.text(t.commonCancel));
    await tester.pumpAndSettle();
    expect(find.byType(ExpansionTile), findsNWidgets(30));
    await tap(find.text(t.syncV2Clear));
    debugPrint('confirming history removal');
    await tap(find.text(t.commonConfirm));
    await wait(find.text(t.syncV2NoHistory));
    await tester.runAsync(() async {
      expect(await SyncV2Report.history(store), isEmpty);
      expect((await SyncV2Report.load(store))!.success, isTrue);
      expect(await SyncV2Report.history(peerStore), hasLength(1));
    });
    debugPrint('confirmed history and latest report are independent');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, timeout: const Timeout(Duration(minutes: 4)));
}
