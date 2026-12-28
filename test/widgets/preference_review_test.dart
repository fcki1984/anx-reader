import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/sync_status.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/providers/tags.dart';
import 'package:anx_reader/providers/total_reading_time.dart';
import 'package:anx_reader/widgets/bookshelf/sync_status_bottom_sheet.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/providers/preferences_sync.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/v2/book_preference_review.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/widgets/book_notes/thought_review.dart';
import 'package:anx_reader/widgets/bookshelf/sync_button.dart';
import 'package:anx_reader/widgets/bookshelf/sync_local_changes.dart';
import 'package:anx_reader/widgets/bookshelf/sync_report_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Files extends SyncStatus {
  @override
  Future<SyncStatusModel> build() async => const SyncStatusModel(
      localOnly: [],
      remoteOnly: [],
      both: [],
      nonExistent: [],
      downloading: [],
      uploading: []);
}

class _Tags extends BookTagEditor {
  @override
  Future<BookTagState> build(int bookId) async =>
      const BookTagState(tags: [], attachedIds: {});
}

class _Sync extends Notifier<SyncStateModel> implements Sync {
  final downloads = <Book>[];
  int retries = 0;
  @override
  String? get lastSyncError => null;
  @override
  SyncStateModel build() => Sync.initialState;
  @override
  Future<bool> downloadBook(Book book) async {
    downloads.add(book);
    return true;
  }

  @override
  Future<void> syncData(SyncDirection direction, WidgetRef? ref,
      {SyncTrigger trigger = SyncTrigger.auto,
      bool bypassCooldown = false}) async {
    retries++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
      'Settings row exposes titles, single download and source values, only actionable items count',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud({
      'url': 'https://example.test',
      'libraryId': 'widget',
      'generation': 'a',
      'deviceId': 'phone',
      'token': 'fixture'
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    Prefs().syncComicFiles = true;
    final sync = _Sync();
    final digest = '7316b521${'a' * 24}';
    final row = Book.mock().copyWith(
        id: 5, title: 'The book', filePath: 'file/story.cbz', md5: digest);
    final waiting =
        PreferenceIssue(PreferenceGroup.books, 'md5:$digest', [], (_) async {},
            book: BookPreferenceReview([row], BookReviewReason.waiting),
            details: const [
              {'comic.width': 72}
            ]);
    final failed = PreferenceIssue(PreferenceGroup.shelf, '', [], (_) async {},
        failed: true);
    final missing =
        PreferenceIssue(PreferenceGroup.reading, 'font', [], (_) async {});
    final items = <PreferenceIssue>[waiting];
    int? chosen;
    late PreferenceIssue choice;
    choice = PreferenceIssue(
        PreferenceGroup.reading, 'readStyle', ['Laptop', 'Tablet'], (i) async {
      chosen = i;
      items.remove(choice);
    }, localOptions: const {
      0
    }, details: const [
      {'style.lineHeight': 1.6, 'style.fontSize': 1.4},
      {'style.lineHeight': 1.8, 'style.fontSize': 1.4},
    ]);
    final completed = SyncV2Report(completedAt: DateTime(2026), modules: const {
      SyncV2Module.settings: SyncV2Status.completed,
    });
    var report = completed;
    final container = ProviderContainer(overrides: [
      syncProvider.overrideWith(() => sync),
      syncStatusProvider.overrideWith(_Files.new),
      bookDetailTimesProvider(row.id).overrideWith((_) async => []),
      bookDetailOrdinalProvider(row.id).overrideWith((_) async => null),
      bookTagEditorProvider(row.id).overrideWith(_Tags.new),
      syncLocalChangesProvider.overrideWith((ref) => {}),
      preferenceIssuesProvider.overrideWith((ref) async => items.toList()),
      syncV2ReportProvider.overrideWith((ref) async => report),
      pendingThoughtsProvider.overrideWith((ref) async => []),
      deletionReviewProvider.overrideWith((ref) async => null),
      readingConflictsProvider.overrideWith((ref) async => []),
    ]);
    addTearDown(() async {
      container.dispose();
      await tester.binding.setSurfaceSize(null);
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    for (final locale in [
      const Locale('en'),
      const Locale('zh'),
      const Locale('zh', 'CN'),
      const Locale('zh', 'TW')
    ]) {
      items
        ..clear()
        ..add(waiting);
      container.invalidate(preferenceIssuesProvider);
      sync.downloads.clear();
      chosen = null;
      final desktop = locale.countryCode == 'CN';
      await tester.binding.setSurfaceSize(
          desktop ? const Size(960, 840) : const Size(320, 640));
      await tester.pumpWidget(UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            key: UniqueKey(),
            theme: ThemeData(
                platform:
                    desktop ? TargetPlatform.windows : TargetPlatform.android),
            locale: locale,
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: const Scaffold(
                body: Column(children: [
              SyncButton(),
              Expanded(
                  child: SyncStatusBottomSheet(
                      dbPath: '/tmp/synthetic-preference-test')),
            ])),
          )));
      await tester.pumpAndSettle();
      final t = L10n.of(tester.element(find.byType(SyncReportView)));
      expect(find.byType(Badge), findsNothing);
      expect(find.text(t.syncReviewOutstanding), findsNothing);
      expect(find.text('The book'), findsNothing);
      await tap(find.text(t.syncPrefWaiting(1)));
      expect(find.text('The book'), findsOneWidget);
      expect(find.textContaining('7316b521'), findsNothing);
      expect(find.textContaining('${t.comicWidth} 72%'), findsOneWidget);
      expect(find.text(t.readingPageBookDetails), findsOneWidget);
      expect(sync.downloads, isEmpty);
      await tap(find.text(t.readingPageBookDetails));
      expect(
          tester.widget<BookDetail>(find.byType(BookDetail)).book.id, row.id);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(sync.downloads, isEmpty);
      await tap(find.text(t.bookshelfDownload));
      expect(sync.downloads.single.id, 5);
      items.addAll([choice, missing, failed]);
      container.invalidate(preferenceIssuesProvider);
      await tester.pumpAndSettle();
      expect(find.textContaining(t.syncPrefChoices(1)), findsOneWidget);
      expect(find.textContaining(t.syncPrefFailed(1)), findsOneWidget);
      expect(find.textContaining(t.syncPrefBlocked(1)), findsOneWidget);
      expect(find.text('3'), findsOneWidget);
      expect(find.textContaining(t.syncPrefMissingFont), findsOneWidget);
      expect(find.text(t.downloadFonts), findsOneWidget);
      await tap(find.textContaining(t.syncPreferenceConflict));
      expect(
          find.textContaining('${t.syncReadingHere} · Laptop'), findsOneWidget);
      expect(find.textContaining('${t.readingPageLineSpacing} 1.6'),
          findsOneWidget);
      expect(find.textContaining(t.readingPageFontSize), findsNothing);
      await tap(find.textContaining('Anx Cloud · Tablet'));
      await tap(find.text(t.syncReadingChoose));
      expect(chosen, 1);
      expect(find.textContaining(t.syncPrefChoices(1)), findsNothing);
      expect(find.text('2'), findsOneWidget);
      await tap(find.text(t.syncV2Retry).first);
      expect(sync.retries, greaterThan(0));
      await tap(find.text(t.syncV2PendingTab));
      expect(find.text('The book'), findsNothing);
      expect(find.textContaining(t.syncPrefMissingFont), findsOneWidget);
      report = SyncV2Report(
          completedAt: DateTime(2026),
          modules: const {SyncV2Module.settings: SyncV2Status.failed},
          errors: const {SyncV2Module.settings: SyncFailure.network});
      container.invalidate(syncV2ReportProvider);
      await tester.pumpAndSettle();
      expect(find.text(t.syncV2ReportSettings), findsOneWidget);
      expect(find.textContaining(t.syncPrefFailed(1)), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      report = completed;
      container.invalidate(syncV2ReportProvider);
      items
        ..clear()
        ..add(waiting);
      container.invalidate(preferenceIssuesProvider);
      await tester.pumpAndSettle();
      expect(find.text(t.syncV2NoPending), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });
}
