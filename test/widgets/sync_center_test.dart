import 'dart:async';
import 'package:anx_reader/widgets/bookshelf/sync_download_preview.dart';
import 'package:anx_reader/widgets/bookshelf/sync_local_changes.dart';
import 'package:anx_reader/widgets/bookshelf/sync_button.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/models/book_note.dart';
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
import 'package:anx_reader/providers/preferences_sync.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/sync/v2/sync_book_change.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/widgets/bookshelf/legacy_sync_permissions.dart';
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

  final downloads = <List<int>>[];
  @override
  Future<void> downloadMultipleBooks(List<int> bookIds) async {
    downloads.add(bookIds);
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
  SyncStateModel build() => Sync.initialState;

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

class _ChangingFiles extends SyncStatus {
  _ChangingFiles(this.read);
  final Future<SyncStatusModel> Function() read;

  @override
  Future<SyncStatusModel> build() => read();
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
  testWidgets('216 preserve history on refresh only for the same account',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = Prefs();
    await prefs.initPrefs();
    const account = {'url': 'https://reader.example/dav', 'username': 'A'};
    prefs.setSyncInfo(SyncProtocol.webdav, account);
    prefs.saveWebdavStatus(true);
    final report = SyncV2Report(
        completedAt: DateTime(2026, 12, 12),
        modules: const {SyncV2Module.library: SyncV2Status.completed});
    final waiting = Completer<List<SyncV2Report>>();
    var reads = 0;
    final container = ProviderContainer(overrides: [
      syncV2HistoryProvider.overrideWith(
          (ref, _) async => ++reads == 1 ? [report] : await waiting.future),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
            locale: Locale('en'),
            supportedLocales: L10n.supportedLocales,
            localizationsDelegates: L10n.localizationsDelegates,
            home: Scaffold(body: SyncHistoryView()))));
    await tester.pumpAndSettle();
    final row = find.byType(ExpansionTile);
    final y = tester.getTopLeft(row).dy;
    container.invalidate(syncV2HistoryProvider);
    await tester.pump();
    await tester.pump();
    expect(tester.getTopLeft(row).dy, y);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    prefs.setSyncInfo(SyncProtocol.webdav, {...account, 'username': 'B'});
    await tester.pump();
    await tester.pump();
    expect(row, findsNothing);
    waiting.complete([]);
    await tester.pumpAndSettle();
    expect(find.text('No sync history yet.'), findsOneWidget);
  });

  testWidgets(
      'sync center keeps pending items after clearing history on a narrow screen',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().saveWebdavStatus(true);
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
            progressSource: 'Study tablet',
            notes: 7,
            noteColorsChanged: 2,
            noteTextChanged: 1,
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
                  'digest', 3, 3, ['The seashore', 'The mountain', 'The sea'],
                  sources: ['Old laptop', 'Calibre'])),
          pendingThoughtsProvider.overrideWith((ref) async => []),
          syncV2ReportProvider.overrideWith((ref) async => report),
          syncV2HistoryProvider
              .overrideWith((ref, _) async => sync.clears == 0 ? [report] : []),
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
    expect(find.textContaining('Progress from Study tablet'), findsOneWidget);
    expect(find.textContaining('Notes changed 2'), findsOneWidget);
    expect(find.textContaining('Only the color changed 2'), findsOneWidget);
    expect(
        find.textContaining('Excerpt or note text changed 1'), findsOneWidget);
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
    expect(find.textContaining('Old laptop · Calibre'), findsOneWidget);
    await tap('Accept deletion');
    expect(find.textContaining('Old laptop · Calibre'), findsNWidgets(2));
    await tap('Cancel');
    expect(sync.keep, isNull);
    expect(sync.retries, 0);
    await tap('Accept deletion');
    Prefs().setSyncInfo(SyncProtocol.webdav,
        {'url': 'https://other.example', 'username': 'Bob'});
    await tester.pumpAndSettle();
    expect(
        find.textContaining('account or permissions changed'), findsOneWidget);
    expect(
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining('Old laptop')),
        findsNothing);
    expect(
        find.descendant(
            of: find.byType(TextButton),
            matching: find.text('Accept deletion')),
        findsOneWidget); // Only the original card, no dialog action.
    await tap('Cancel');
    Prefs().setSyncInfo(SyncProtocol.webdav, null);
    await tester.pumpAndSettle();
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
      if (find.text(label).evaluate().isEmpty) {
        await t.scrollUntilVisible(find.text(label), 180,
            scrollable: find.byType(Scrollable).first);
      }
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
    expect(find.text('Versions to review'), findsOneWidget);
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

  const current = {
    'url':
        'https://reader:password-in-url@books.example:9443/private-folder?token=hidden',
    'username': 'Alice',
    'password': 'private-key',
  };

  Future<void> mount(WidgetTester tester, Widget content) async {
    tester.view.physicalSize = const Size(340, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: Scaffold(body: SingleChildScrollView(child: content))));
    await tester.pumpAndSettle();
  }

  testWidgets(
      'grouped reports distinguish transfers, failures and current key permissions',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = Prefs();
    await prefs.initPrefs();
    prefs.setSyncInfo(SyncProtocol.webdav, current);
    prefs.syncGeneralSettings = true;
    prefs.syncAiApiKeys = true;
    final report = SyncV2Report(
      completedAt: DateTime(2026, 12, 12),
      modules: const {
        SyncV2Module.library: SyncV2Status.failed,
        SyncV2Module.files: SyncV2Status.failed,
        SyncV2Module.vectors: SyncV2Status.skipped,
        SyncV2Module.settings: SyncV2Status.completed,
        SyncV2Module.roles: SyncV2Status.completed,
        SyncV2Module.skills: SyncV2Status.disabled,
        SyncV2Module.memories: SyncV2Status.completed,
      },
      uploaded: const {SyncV2Module.roles},
      applied: const {SyncV2Module.memories, SyncV2Module.files},
      failedDevices: const {'old-tablet': SyncFailure.data},
      failedFiles: const {
        'chapter.epub': SyncFailure.conflict,
        'cover.jpg': SyncFailure.network
      },
    );
    Future<void> show({bool historical = false, bool pending = false}) => mount(
        tester,
        SyncReportView(
            report: report,
            onRetry: () {},
            historical: historical,
            pendingOnly: pending));
    await show();
    for (final title in [
      'Library records',
      'Files and vectors',
      'Personal data',
      'Preferences',
      'API keys',
      'Uploaded to WebDAV',
      'Updated on this device',
      'Downloaded from WebDAV',
      'No changes',
      'Off',
      'Not run',
      'Waiting for the library to sync successfully.',
      'AI and translation keys · Allowed',
      'Current permissions on this device'
    ]) {
      expect(find.text(title), findsOneWidget, reason: title);
    }
    expect(find.textContaining('Other devices may still need'), findsOneWidget);
    expect(find.textContaining('Copies on WebDAV'), findsOneWidget);
    expect(find.textContaining('Saved reading themes sync'), findsOneWidget);
    expect(find.textContaining('private-key'), findsNothing);
    prefs.syncGeneralSettings = false;
    await tester.pumpAndSettle();
    expect(find.text('AI and translation keys · Not allowed'), findsOneWidget);
    final access = PreferenceAccess.current();
    await access.setEnabled(PreferenceGroup.search, true);
    await tester.pumpAndSettle();
    expect(find.text('Web search settings · Allowed'), findsOneWidget);
    expect(find.text('Include narration and search keys · Not allowed'),
        findsOneWidget);
    await access.setIncludeServiceKeys(true);
    await tester.pumpAndSettle();
    expect(find.text('Include narration and search keys · Allowed'),
        findsOneWidget);
    expect(find.text('AI and translation keys · Not allowed'), findsOneWidget);
    await access.setEnabled(PreferenceGroup.search, false);
    await tester.pumpAndSettle();
    expect(find.text('Include narration and search keys · Not allowed'),
        findsOneWidget);
    await show(pending: true);
    for (final name in ['old-tablet', 'chapter.epub', 'cover.jpg']) {
      expect(find.text(name), findsOneWidget);
    }
    expect(find.textContaining('The file changed on WebDAV'), findsOneWidget);
    expect(find.textContaining('Connection interrupted'), findsOneWidget);
    expect(find.textContaining('Sync data is incomplete'), findsOneWidget);
    expect(find.text('Custom roles'), findsNothing);
    expect(find.text('Sync again'), findsOneWidget);
    await show(historical: true);
    expect(find.text('old-tablet'), findsOneWidget);
    expect(find.text('Sync again'), findsNothing);
    expect(find.text('Current permissions on this device'), findsNothing);
    expect(find.textContaining('AI and translation keys'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'legacy grants need an explicit, current account and conceal URL credentials',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'syncGeneralSettings': true,
      'syncAppearanceSettings': true,
      'syncAiApiKeys': true,
      'syncAiHistory': true,
      pendingAiHistoryDeletesKey: ['hidden-history-id'],
    });
    final prefs = Prefs();
    await prefs.initPrefs();
    int resolved = 0;
    await mount(tester, LegacySyncPermissions(onResolved: () => resolved++));
    final title = find.text('Review previous sync permissions');
    expect(title, findsNothing);
    prefs.setSyncInfo(SyncProtocol.webdav, current);
    await tester.pumpAndSettle();
    final scope = prefs.syncAccountScope!;
    expect(prefs.syncAiApiKeys, isFalse);
    Future<void> tap(Finder item) async {
      await tester.ensureVisible(item);
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    await tap(title);
    expect(find.textContaining('books.example:9443 · Alice'), findsOneWidget);
    for (final secret in [
      'password-in-url',
      'hidden',
      'private-folder',
      'private-key'
    ]) {
      expect(find.textContaining(secret), findsNothing);
    }
    for (final label in [
      'General & AI',
      'Layout & Appearance',
      'AI Chat History',
      'Translation API Keys',
      'pending deletions',
      'plain text on WebDAV'
    ]) {
      expect(find.textContaining(label), findsOneWidget);
    }
    await tap(find.text('Cancel'));
    expect(prefs.legacySyncAccountScope, isNull);
    await tap(title);
    prefs.setSyncInfo(SyncProtocol.webdav, {...current, 'username': 'Bob'});
    await tester.pumpAndSettle();
    expect(
        find.textContaining('account or permissions changed'), findsOneWidget);
    expect(find.text('Use for this account'), findsNothing);
    expect(prefs.syncAiApiKeys, isFalse);
    await tap(find.text('Cancel'));
    expect(resolved, 0);
    prefs.setSyncInfo(SyncProtocol.webdav, current);
    prefs.syncAiHistory = false;
    await tester.pumpAndSettle();
    await tap(title);
    await tap(find.text('Use for this account'));
    expect(prefs.legacySyncAccountScope, scope);
    expect(prefs.syncGeneralSettings, isTrue);
    expect(prefs.syncAppearanceSettings, isTrue);
    expect(prefs.syncAiApiKeys, isTrue);
    expect(prefs.syncAiHistory, isFalse);
    expect(resolved, 1);
    expect(title, findsNothing);
    prefs.setSyncInfo(SyncProtocol.webdav, {...current, 'username': 'Bob'});
    await tester.pumpAndSettle();
    expect(prefs.syncAiApiKeys, isFalse);
    expect(prefs.syncGeneralSettings, isFalse);
    expect(title, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('legacy records alone are reviewable and can be left unused',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      pendingAiHistoryDeletesKey: ['private-deletion'],
      'bookshelfListView': true,
    });
    final prefs = Prefs();
    await prefs.initPrefs();
    prefs.setSyncInfo(SyncProtocol.webdav, current);
    await mount(tester, const LegacySyncPermissions());
    final title = find.text('Review previous sync permissions');
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(find.text('Previously enabled'), findsNothing);
    expect(find.textContaining('pending deletions'), findsOneWidget);
    expect(find.textContaining('private-deletion'), findsNothing);
    await tester.tap(find.text('Start fresh'));
    await tester.pumpAndSettle();
    expect(prefs.hasLegacySyncRecords, isFalse);
    expect(prefs.legacySyncAccountScope, '');
    expect(prefs.bookshelfListView, isTrue);
    expect(prefs.syncAiHistory, isFalse);
    expect(title, findsNothing);
    expect(tester.takeException(), isNull);
  });
  const emptyFiles = SyncStatusModel(
      localOnly: [],
      remoteOnly: [],
      both: [],
      nonExistent: [],
      downloading: [],
      uploading: []);
  const batch = SyncStatusModel(localOnly: [
    1
  ], both: [
    5
  ], remoteOnly: [
    2,
    3,
    6
  ], nonExistent: [
    4
  ], downloading: [], uploading: [], remoteDetails: {
    2: SyncBookFile(title: 'A new book', bytes: 2048, comic: false),
    3: SyncBookFile(title: 'Illustrations', bytes: 9000000, comic: true),
    4: SyncBookFile(title: 'Unavailable book', bytes: null, comic: false),
    6: SyncBookFile(title: 'Missing size', bytes: null, comic: false),
  });

  Future<_LocalSync> showCenter(
      WidgetTester tester, Future<SyncStatusModel> Function() files,
      {int? space,
      Widget? body,
      List<ThoughtConflict> thoughts = const [],
      List<PreferenceIssue> issues = const [],
      DeletionReview? deletion}) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = Prefs();
    await prefs.initPrefs();
    prefs.setSyncInfo(SyncProtocol.webdav, current);
    prefs.saveWebdavStatus(true);
    prefs.syncCompletedToast = false;
    final sync = _LocalSync();
    addTearDown(SyncDirtyTracker.instance.resetForTesting);
    tester.view.physicalSize = const Size(340, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        syncProvider.overrideWith(() => sync),
        localPendingBooksProvider.overrideWith((ref) async => {
              for (final e in SyncDirtyTracker.instance.changedBooks.entries)
                'Edited book #${e.key}': e.value,
            }),
        syncStatusProvider.overrideWith(() => _ChangingFiles(files)),
        availableBookBytesProvider.overrideWith((ref) async => space),
        pendingThoughtsProvider.overrideWith((ref) async => thoughts),
        preferenceIssuesProvider.overrideWith((ref) async => issues),
        deletionReviewProvider.overrideWith((ref) async => deletion),
        readingConflictsProvider.overrideWith((ref) async => []),
        syncV2ReportProvider.overrideWith((ref) async => SyncV2Report(
              completedAt: DateTime(2026, 12, 12),
              modules: const {SyncV2Module.library: SyncV2Status.completed},
            )),
      ],
      child: MaterialApp(
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: Scaffold(
            body: body ?? const SyncStatusBottomSheet(dbPath: '/not-used')),
      ),
    ));
    await tester.pump();
    return sync;
  }

  Future<void> tapLabel(WidgetTester tester, String title) async {
    final button = find.text(title).last;
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
  }

  testWidgets(
      'checking, offline, retry and missing copies never claim all books are local',
      (tester) async {
    final result = Completer<SyncStatusModel>();
    var attempts = 0;
    await showCenter(tester, () async {
      if (attempts++ == 0) return result.future;
      return emptyFiles.copyWith(nonExistent: [1]);
    });
    // Let the localization delegates finish while the listing is still pending.
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.text('Checking book files…'), findsOneWidget);
    expect(find.text('Download All Books'), findsNothing);
    result.complete(emptyFiles.copyWith(directoryKnown: false));
    await tester.pumpAndSettle();
    expect(find.textContaining('Book locations are unknown'), findsOneWidget);
    expect(find.text('Download All Books'), findsNothing);
    await tapLabel(tester, 'Retry');
    expect(find.textContaining('missing on both'), findsOneWidget);
    expect(find.text('No books are available to download.'), findsOneWidget);
    expect(find.textContaining('have a local file'), findsNothing);
    expect(find.text('Download All Books'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an empty shelf has no downloads and no all-local claim',
      (tester) async {
    await showCenter(tester, () async => emptyFiles);
    await tester.pumpAndSettle();
    expect(find.text('No books are available to download.'), findsOneWidget);
    expect(find.textContaining('have a local file'), findsNothing);
    expect(find.text('Download All Books'), findsNothing);
  });

  testWidgets('enabling comics changes both the download list and size',
      (tester) async {
    final onlyComic = emptyFiles.copyWith(
      remoteOnly: [3],
      remoteDetails: {
        3: SyncBookFile(title: 'Illustrations', bytes: 4096, comic: true)
      },
    );
    final sync = await showCenter(tester, () async => onlyComic, space: 8192);
    await tester.pumpAndSettle();
    expect(find.text('No books are available to download.'), findsOneWidget);
    expect(find.textContaining('To transfer CBZ files'), findsOneWidget);
    expect(find.text('Download All Books'), findsNothing);
    Prefs().syncComicFiles = true;
    await tester.pumpAndSettle();
    await tapLabel(tester, 'Download All Books');
    expect(find.textContaining('4.0 KiB'), findsOneWidget);
    expect(find.textContaining('8.0 KiB'), findsOneWidget);
    Prefs().syncComicFiles = false;
    await tester.pumpAndSettle();
    expect(find.textContaining('file list changed'), findsOneWidget);
    expect(find.text('Download'), findsNothing);
    await tapLabel(tester, 'Cancel');
    expect(sync.downloads, isEmpty);
  });

  testWidgets('books already available locally need no download',
      (tester) async {
    await showCenter(
        tester, () async => emptyFiles.copyWith(localOnly: [1], both: [3]));
    await tester.pumpAndSettle();
    expect(find.textContaining('have a local file'), findsOneWidget);
    expect(find.text('Download All Books'), findsNothing);
  });

  testWidgets(
      'preview skips comics and unavailable books, warns about unknown sizes and waits for consent',
      (tester) async {
    final sync = await showCenter(tester, () async => batch);
    await tester.pumpAndSettle();
    await tapLabel(tester, 'Download All Books');
    expect(sync.downloads, isEmpty);
    expect(find.textContaining('2.0 KiB'), findsOneWidget);
    expect(find.textContaining('Size unknown'), findsOneWidget);
    expect(find.textContaining('Available space unknown'), findsOneWidget);
    expect(find.textContaining('Skipped because neither copy exists'),
        findsOneWidget);
    expect(find.textContaining('Skipped because comic file sync is off'),
        findsOneWidget);
    expect(find.textContaining('Already on this device'), findsOneWidget);
    await tester.tap(find.textContaining('Books to download'));
    await tester.pumpAndSettle();
    expect(find.text('A new book'), findsOneWidget);
    expect(find.text('Missing size'), findsOneWidget);
    await tapLabel(tester, 'Download');
    expect(sync.downloads, [
      [2, 6]
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'insufficient space and a changed account block the old download confirmation',
      (tester) async {
    final sync = await showCenter(tester, () async => batch, space: 1024);
    await tester.pumpAndSettle();
    await tapLabel(tester, 'Download All Books');
    expect(find.textContaining('not enough space'), findsOneWidget);
    final button = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, 'Download'));
    expect(button.onPressed, isNull);
    Prefs().setSyncInfo(SyncProtocol.webdav, {...current, 'username': 'Bob'});
    await tester.pumpAndSettle();
    expect(find.textContaining('file list changed'), findsOneWidget);
    expect(find.text('Download'), findsNothing);
    expect(find.textContaining('2.0 KiB'), findsNothing);
    await tapLabel(tester, 'Cancel');
    expect(sync.downloads, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a missing setting appears in the cloud badge and pending tab',
      (tester) async {
    await showCenter(tester, () async => emptyFiles,
        issues: [
          PreferenceIssue(PreferenceGroup.narration,
              PreferenceGroup.narration.name, const [], (_) async {})
        ],
        body: const Column(children: [
          SyncButton(),
          Expanded(child: SyncStatusBottomSheet(dbPath: '/not-used')),
        ]));
    await tester.pumpAndSettle();
    expect(find.byTooltip('1 need attention'), findsOneWidget);
    await tapLabel(tester, 'Pending');
    expect(find.text('Narration settings'), findsOneWidget);
    expect(find.text('Source · Not provided. Keep current value.'),
        findsOneWidget);
    expect(find.text('Nothing needs a retry.'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'a cloud badge includes thoughts and deletion review even with success toasts disabled',
      (tester) async {
    await showCenter(tester, () async => emptyFiles,
        body: const SyncButton(),
        deletion: const DeletionReview('digest', 2, 1, ['Delete?']),
        thoughts: [
          ThoughtConflict(
              BookNote(
                  bookId: 1,
                  content: '',
                  cfi: 'a',
                  chapter: '',
                  type: 'thought:v1:user:1',
                  color: '',
                  updateTime: DateTime(2026)),
              'Drafts',
              ThoughtVersions.initial(HlcTimestamp.zero, 'First'))
        ]);
    await tester.pumpAndSettle();
    expect(find.byTooltip('2 need attention'), findsOneWidget);
    expect(find.byIcon(Icons.sync_problem_outlined), findsOneWidget);
    expect(find.byIcon(Icons.cloud_done_outlined), findsNothing);
  });

  testWidgets(
      'local changes update the cloud and pending page even when auto-sync is off',
      (tester) async {
    await showCenter(tester, () async => emptyFiles,
        body: const Column(children: [
          SyncButton(),
          Expanded(child: SyncStatusBottomSheet(dbPath: '/not-used')),
        ]));
    await tester.pumpAndSettle();
    final tracker = SyncDirtyTracker.instance;
    Prefs().autoSync = false;
    await tapLabel(tester, 'Pending');
    expect(find.text('Nothing needs a retry.'), findsOneWidget);
    tracker.markCoreDirty(bookId: 31);
    final snapshot = tracker.localRevision;
    tracker.markCoreDirty(bookId: 32);
    tracker.markAiHistoryDirty(titles: {'one': 'My unfinished chat'});
    tracker.markSyncedUpTo(snapshot);
    await tester.pumpAndSettle();
    expect(find.byTooltip('1 need attention'), findsOneWidget);
    expect(find.text('Nothing needs a retry.'), findsNothing);
    expect(find.text('Local changes awaiting sync'), findsOneWidget);
    expect(find.textContaining('Edited book #31'), findsNothing);
    expect(find.textContaining('Edited book #32'), findsOneWidget);
    expect(
        find.textContaining('Library, notes and progress · '), findsOneWidget);
    expect(find.textContaining('My unfinished chat'), findsNothing);
    Prefs().syncAiHistory = true;
    await tester.pumpAndSettle();
    expect(find.byTooltip('2 need attention'), findsOneWidget);
    expect(find.textContaining('My unfinished chat'), findsOneWidget);
    tracker.markSyncedUpTo(tracker.localRevision, clearAiHistory: true);
    await tester.pumpAndSettle();
    expect(find.text('Nothing needs a retry.'), findsOneWidget);
    expect(find.byIcon(Icons.cloud_done_outlined), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
