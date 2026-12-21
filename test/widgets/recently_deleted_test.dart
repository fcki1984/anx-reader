import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/bookshelf/book_bottom_sheet.dart';
import 'package:anx_reader/widgets/bookshelf/recently_deleted_page.dart';
import 'package:anx_reader/widgets/bookshelf/sync_local_changes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book book;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('anx-recently-deleted');
    testDocumentsPathOverride = root.path;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    book = Book.mock().copyWith(
        id: -1, title: '旧书', filePath: 'file/missing.cbz', md5: 'no-file');
    book.id = await bookDao.insertBook(book);
  });
  tearDown(() async {
    SyncDirtyTracker.instance.resetForTesting();
    await DBHelper.close();
    testDocumentsPathOverride = null;
    await root.delete(recursive: true);
  });

  test(
      'pending book names come from SQLite and a later note survives an earlier publication',
      () async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final tracker = SyncDirtyTracker.instance;
    final start = tracker.localRevision;
    final first = await c.read(localPendingBooksProvider.future);
    expect(first.keys, contains(book.title));
    tracker.markCoreDirty(bookId: book.id);
    tracker.markSyncedUpTo(start);
    expect(tracker.changedBooks.keys, contains(book.id));
    tracker.markSyncedUpTo(tracker.localRevision);
    expect(tracker.changedBooks, isEmpty);
  });

  testWidgets(
      'A27 a missing CBZ warns before removal and restoration, Cancel keeps the entry',
      (t) async {
    t.view.physicalSize = const Size(320, 680);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
      builder: FlutterSmartDialog.init(),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh', 'CN'),
      home: Consumer(builder: (context, ref, _) {
        final rows = ref.watch(bookListProvider);
        return Scaffold(
            body: Column(children: [
          if (rows.valueOrNull?.isNotEmpty == true)
            TextButton(
                onPressed: () => showModalBottomSheet<void>(
                    context: context,
                    builder: (_) => BookBottomSheet(book: book)),
                child: const Text('open')),
          if (ref.read(bookListProvider.notifier).hasRecentlyDeleted)
            TextButton(
                onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const RecentlyDeletedPage())),
                child: const Text('bin')),
        ]));
      }),
    )));
    Future<void> waitFor(Finder finder) async {
      for (var i = 0; i < 80 && finder.evaluate().isEmpty; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await t.pump(const Duration(milliseconds: 50));
      }
      await t.pumpAndSettle();
      expect(finder, findsOneWidget);
    }

    await waitFor(find.text('open'));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    final l = L10n.of(t.element(find.byType(BookBottomSheet)));
    await t.tap(find.byIcon(Icons.delete_outline));
    await t.pumpAndSettle();
    expect(find.text(l.shelfTrashMissing), findsOneWidget);
    expect(find.text(l.shelfTrashConfirm(book.title)), findsOneWidget);
    await t.tap(find.widgetWithText(FilledButton, l.commonDelete));
    await waitFor(find.text('bin'));
    await t.tap(find.text('bin'));
    await waitFor(find.text(l.shelfTrashRestore));
    expect(find.textContaining(l.shelfTrashUnavailable), findsOneWidget);
    await t.tap(find.text(l.shelfTrashRestore));
    await t.pumpAndSettle();
    expect(find.text(l.shelfTrashMissing), findsOneWidget);
    await t.tap(find.text(l.commonCancel));
    await waitFor(find.text(l.shelfTrashRestore));
    expect(find.text(book.title), findsOneWidget);
    await t.tap(find.text(l.shelfTrashRestore));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(FilledButton, l.shelfTrashRestore));
    await waitFor(find.text(l.shelfRecentlyDeletedEmpty));
    await t.tap(find.byType(BackButton));
    await waitFor(find.text('open'));
    expect(find.text('bin'), findsNothing);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
