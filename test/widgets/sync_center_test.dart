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

    await tap('Pending');
    expect(find.textContaining('Connection interrupted'), findsOneWidget);
    expect(find.textContaining('25% → 75%'), findsNothing);
    await tap('Sync again');
    expect(sync.retries, 1);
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
}
