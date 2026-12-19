import 'package:anx_reader/service/sync/v2/deletion_review.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/page/settings_page/reading_sync.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/reading_data_sync.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:anx_reader/widgets/book_notes/thought_review.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/models/sync_status.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/sync/v2/sync_book_change.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/widgets/bookshelf/sync_report_view.dart';
import 'package:anx_reader/widgets/bookshelf/sync_status_bottom_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LocalSync extends Notifier<SyncStateModel> implements Sync {
  final choices = <String?>[];
  @override
  Future<void> chooseReadingVersion(
      ReadingConflict conflict, String? chosen) async {
    choices.add(chosen);
    ref.invalidate(readingConflictsProvider);
  }

  bool? keep;
  @override
  Future<void> chooseDeletion(DeletionReview review,
      {required bool keep}) async {
    this.keep = keep;
  }

  int retries = 0;
  int clears = 0;

  @override
  SyncStateModel build() => Sync().build();

  @override
  String? get lastSyncError => null;

  @override
  Future<void> clearSyncV2History() async {
    clears++;
    ref.invalidate(syncV2HistoryProvider);
  }

  @override
  Future<void> syncData(SyncDirection direction, WidgetRef? ref,
      {SyncTrigger trigger = SyncTrigger.auto}) async {
    expect(direction, SyncDirection.both);
    expect(trigger, SyncTrigger.manual);
    retries++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LocalFiles extends SyncStatus {
  @override
  Future<SyncStatusModel> build() async => const SyncStatusModel(
      localOnly: [1],
      remoteOnly: [],
      both: [],
      nonExistent: [],
      downloading: [],
      uploading: []);
}

void main() {
  testWidgets(
      'sync center keeps pending items after clearing history on a narrow screen',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().saveWebdavStatus(true);
    Prefs().syncV2Enabled = true;
    tester.view.physicalSize = const Size(320, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final sync = _LocalSync();
    final report = SyncV2Report(
      completedAt: DateTime(2026, 12, 12, 10),
      trigger: SyncTrigger.auto,
      booksMerged: 1,
      notesMerged: 2,
      modules: const {
        SyncV2Module.library: SyncV2Status.completed,
        SyncV2Module.aiHistory: SyncV2Status.failed,
        SyncV2Module.manifest: SyncV2Status.completed,
      },
      errors: const {SyncV2Module.aiHistory: SyncFailure.network},
      applied: const {SyncV2Module.library},
      changes: const [
        SyncBookChange(
            digest: 'test',
            from: .25,
            to: .75,
            notes: 4,
            thoughtsAdded: 1,
            thoughtsPending: 1)
      ],
    );
    await tester.pumpWidget(ProviderScope(
        overrides: [
          syncProvider.overrideWith(() => sync),
          syncStatusProvider.overrideWith(_LocalFiles.new),
          deletionReviewProvider.overrideWith((ref) async =>
              const DeletionReview(
                  'digest', 3, 3, ['The seashore', 'The mountain', 'The sea'])),
          pendingThoughtsProvider.overrideWith((ref) async => []),
          syncV2ReportProvider.overrideWith((ref) async => report),
          syncV2HistoryProvider
              .overrideWith((ref) async => sync.clears == 0 ? [report] : []),
          syncBookTitlesProvider.overrideWith((ref) async =>
              {'test': 'A very long local title with words that need to wrap'}),
        ],
        child: MaterialApp(
            locale: const Locale('en'),
            supportedLocales: L10n.supportedLocales,
            localizationsDelegates: L10n.localizationsDelegates,
            theme: ThemeData.dark(),
            builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(1.3)),
                child: child!),
            home: const Scaffold(
                body: SyncStatusBottomSheet(dbPath: '/not-used')))));
    await tester.pumpAndSettle();
    expect(find.textContaining('A very long local title'), findsOneWidget);
    expect(find.textContaining('25% → 75%'), findsOneWidget);
    expect(find.textContaining('Notes changed 2'), findsOneWidget);
    expect(find.textContaining('Thoughts to review 1'), findsOneWidget);
    expect(find.textContaining('Thoughts added 1'), findsOneWidget);
    expect(find.textContaining('Automatic'), findsOneWidget);
    expect(tester.takeException(), isNull);
    Future<void> tap(String label) async {
      await tester.ensureVisible(find.text(label).last);
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }

    expect(find.textContaining('The seashore'), findsOneWidget);
    await tap('Accept deletion');
    await tap('Cancel');
    expect(sync.keep, isNull);
    expect(sync.retries, 0);
    await tap('Keep local copies');
    expect(sync.keep, isTrue);
    expect(sync.retries, 1);
    await tap('Pending');
    expect(find.textContaining('Connection interrupted'), findsOneWidget);
    expect(find.textContaining('25% → 75%'), findsNothing);
    await tap('Sync again');
    expect(sync.retries, 2);
    await tap('History');
    await tap('Sync partially complete');
    expect(find.textContaining('25% → 75%'), findsOneWidget);
    expect(find.text('Sync again'), findsNothing);
    await tap('Clear history');
    await tap('Cancel');
    expect(sync.clears, 0);
    await tap('Clear history');
    await tap('Confirm');
    expect(sync.clears, 1);
    expect(find.text('No sync history yet.'), findsOneWidget);
    await tap('Pending');
    expect(find.text('Sync again'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
      'enable only chosen categories, confirm memory and isolate the new destination',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = Prefs();
    await prefs.initPrefs();
    const account = {'url': 'https://example.test/reader', 'username': 'A'};
    prefs.setSyncInfo(SyncProtocol.webdav, account);
    prefs.saveWebdavStatus(true);
    t.view.physicalSize = const Size(340, 740);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: const ReadingSyncPage(),
    )));
    Future<void> tap(String label) async {
      final item = find.text(label).last;
      await t.ensureVisible(item);
      await t.pumpAndSettle();
      await t.tap(item);
      await t.pumpAndSettle();
    }

    await t.pumpAndSettle();
    expect(ReadingData.enabled, isEmpty);
    await tap('Custom roles');
    expect(ReadingData.enabled, {ReadingData.roles});
    await tap('Personal memories');
    await tap('Cancel');
    expect(ReadingData.enabled, {ReadingData.roles});
    await tap('Personal memories');
    await tap('Enable sync');
    expect(ReadingData.enabled, {ReadingData.roles, ReadingData.memories});
    await tap('Personal memories');
    expect(ReadingData.enabled, {ReadingData.roles});
    prefs.setSyncInfo(SyncProtocol.webdav, {...account, 'username': 'B'});
    await t.pumpAndSettle();
    expect(ReadingData.enabled, isEmpty);
    expect(t.widgetList<Switch>(find.byType(Switch)).every((s) => !s.value),
        isTrue);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'pending tab compares local and remote versions and accepts only an explicit selection',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setSyncInfo(SyncProtocol.webdav,
        {'url': 'https://example.test/reader', 'username': 'A'});
    Prefs().saveWebdavStatus(true);
    final scope = ReadingData.account!;
    const kind = ReadingData.roles;
    await kind.enable(scope, true);
    const local = '{"name":"Fiction","body":"Local copy"}';
    const peer = '{"name":"Fiction","body":"Peer copy"}';
    final versions =
        ThoughtVersions.initial(HlcClock(nodeId: 'A').tick(), local)
            .merge(ThoughtVersions.initial(HlcClock(nodeId: 'B').tick(), peer));
    final conflict = (
      account: scope,
      kind: kind,
      id: 'role',
      versions: versions,
      local: local
    );
    final sync = _LocalSync();
    t.view.physicalSize = const Size(320, 680);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
        overrides: [
          syncProvider.overrideWith(() => sync),
          syncStatusProvider.overrideWith(_LocalFiles.new),
          pendingThoughtsProvider.overrideWith((ref) async => []),
          readingConflictsProvider.overrideWith(
              (ref) async => sync.choices.isEmpty ? [conflict] : []),
          syncV2ReportProvider.overrideWith((ref) async => SyncV2Report(
              completedAt: DateTime.now(),
              modules: const {SyncV2Module.roles: SyncV2Status.completed})),
        ],
        child: MaterialApp(
            locale: const Locale('en'),
            theme: ThemeData.dark(),
            supportedLocales: L10n.supportedLocales,
            localizationsDelegates: L10n.localizationsDelegates,
            home: const Scaffold(
                body: SyncStatusBottomSheet(dbPath: '/not-used')))));
    await t.pumpAndSettle();
    await t.tap(find.text('Pending'));
    await t.pumpAndSettle();
    final title = find.text('Custom roles · Pending');
    await t.tap(title);
    await t.pumpAndSettle();
    expect(find.textContaining('Peer copy'), findsOneWidget);
    expect(find.textContaining('Local copy'), findsWidgets);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(sync.choices, isEmpty);
    await t.tap(title);
    await t.pumpAndSettle();
    final choice = find.text('Use this version').last;
    await t.ensureVisible(choice);
    await t.pumpAndSettle();
    await t.tap(choice);
    await t.pumpAndSettle();
    expect(sync.choices, [peer]);
    expect(title, findsNothing);
    expect(t.takeException(), isNull);
  });
}
