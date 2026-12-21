import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/models/sync_status.dart';
import 'package:anx_reader/providers/book_download.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/widgets/bookshelf/book_item.dart';
import 'package:anx_reader/widgets/bookshelf/book_sync_status_icon.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _files = SyncStatusModel(
  remoteOnly: [1, 2],
  localOnly: [3],
  both: [4],
  nonExistent: [5],
  downloading: [],
  uploading: [6],
  remoteDetails: {1: SyncBookFile(title: 'First', bytes: 4194304, comic: false)},
);

class _Locations extends SyncStatus {
  @override
  Future<SyncStatusModel> build() async => _files;
  void failed() => state = AsyncData(_files.copyWith(directoryKnown: false));
}

class _Sync extends Notifier<SyncStateModel> implements Sync {
  final requests = <int>[];
  final reporting = <int, ProgressCallback>{};
  final transfers = <int, Completer<void>>{};

  @override
  SyncStateModel build() => Sync.initialState;

  @override
  Future<bool> downloadBook(Book book) async {
    requests.add(book.id);
    final tracker = ref.read(
        bookDownloadProvider(downloadKey(book, SyncClientFactory.currentClient))
            .notifier);
    try {
      await tracker.track((report) {
        reporting[book.id] = report;
        final done = transfers[book.id] = Completer<void>();
        return done.future;
      });
    } catch (_) {}
    return false;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Book _book(int id) => Book.mock().copyWith(
      id: id,
      title: 'Book $id',
      author: 'Writer $id',
      filePath: 'file/download-$id.epub',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Sync sync;
  late _Locations locations;
  late L10n t;
  setUp(() async {
    SharedPreferences.setMockInitialValues({'webdavStatus': true});
    await Prefs().initPrefs();
    sync = _Sync();
    locations = _Locations();
  });

  Future<void> mount(WidgetTester tester, List<Book> books,
      {BookLayout layout = BookLayout.list,
      double scale = 1,
      double width = 390}) async {
    tester.view.physicalSize = Size(width, 980);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        syncProvider.overrideWith(() => sync),
        syncStatusProvider.overrideWith(() => locations),
      ],
      child: MaterialApp(
        locale: const Locale('zh', 'CN'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: Builder(builder: (context) {
          t = L10n.of(context);
          return MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: Scaffold(
              body: ListView(children: [
                for (final book in books)
                  if (layout == BookLayout.cover)
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: SizedBox(
                        width: 124 * scale,
                        height: 264 * scale,
                        child: BookItem(book: book, layout: layout),
                      ),
                    )
                  else
                    BookItem(book: book, layout: layout),
              ]),
            ),
          );
        }),
      ),
    ));
    await tester.pumpAndSettle();
  }

  for (final layout in BookLayout.values) {
    testWidgets(
        '$layout explains a cloud file on touch and mouse without opening',
        (tester) async {
      await mount(tester, [_book(1)], layout: layout, width: 320, scale: 1.65);
      final icon = find.byType(BookSyncStatusIcon);
      expect(tester.getSize(icon).shortestSide, greaterThanOrEqualTo(40));
      for (final device in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
        await tester.tap(icon, kind: device);
        await tester.pumpAndSettle();
        expect(find.textContaining(t.bookCardCloud, findRichText: true),
            findsOneWidget);
        expect(find.textContaining('4.00 MiB', findRichText: true),
            findsOneWidget);
        expect(sync.requests, isEmpty);
        Tooltip.dismissAllToolTips();
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('Book 1').last);
      await tester.pump();
      expect(sync.requests, [1]);
      expect(find.text(t.bookCardWaiting), findsOneWidget);
      sync.reporting[1]!(1048576, 4194304);
      await tester.pump();
      expect(find.text(t.bookCardRemaining('3.00 MiB')), findsOneWidget);
      sync.transfers[1]!
          .completeError(const SocketException('private endpoint'));
      await tester.pump();
      expect(find.text(t.bookCardNetwork), findsOneWidget);
      await tester.tap(icon);
      await tester.pumpAndSettle();
      expect(find.textContaining(t.syncV2ErrorNetwork, findRichText: true),
          findsOneWidget);
      expect(find.textContaining(t.bookCardRetry, findRichText: true),
          findsOneWidget);
      expect(find.textContaining('private endpoint', findRichText: true),
          findsNothing);
      expect(sync.requests, [1]);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Each location explains itself, including an unavailable listing',
      (tester) async {
    await mount(tester, [
      for (final id in [3, 4, 5, 6, 7]) _book(id)
    ]);
    final icons = find.byType(BookSyncStatusIcon);
    for (final (index, label) in [
      t.bookCardLocal,
      t.bookCardBoth,
      t.bookCardAbsent,
      t.bookSyncStatusUploadingTitle,
      t.syncDirectoryLoading,
    ].indexed) {
      await tester.tap(icons.at(index));
      await tester.pumpAndSettle();
      expect(find.text(label, findRichText: true), findsOneWidget);
    }
    locations.failed();
    await tester.pumpAndSettle();
    await tester.tap(icons.last);
    await tester.pumpAndSettle();
    expect(
        find.text(t.syncDirectoryUnknown, findRichText: true), findsOneWidget);
    expect(sync.requests, isEmpty);
  });

  testWidgets(
      'Parallel downloads retain separate remaining sizes and retry errors',
      (tester) async {
    await mount(tester, [_book(1), _book(2)], width: 980);
    for (final n in [1, 2, 1]) {
      await tester.tap(find.text('Book $n').last);
      await tester.pump();
    }
    expect(sync.requests, [1, 2]);
    sync.reporting[1]!(1, 513);
    sync.reporting[2]!(10, -1);
    await tester.pump();
    expect(find.text(t.bookCardRemaining('512 B')), findsOneWidget);
    expect(find.textContaining(t.syncBatchUnknownSize), findsOneWidget);
    sync.reporting[2]!(20, 20);
    await tester.pump();
    expect(find.text(t.bookCardVerifying), findsOneWidget);
    sync.transfers[2]!.completeError(const FormatException('wrong copy'));
    await tester.pump();
    expect(find.text(t.bookCardMismatch), findsOneWidget);
    expect(find.text(t.bookCardRemaining('512 B')), findsOneWidget);
    await tester.tap(find.text('Book 2').last);
    await tester.pump();
    expect(sync.requests, [1, 2, 2]);
    expect(find.text(t.bookCardMismatch), findsNothing);
    expect(find.text(t.bookCardWaiting), findsOneWidget);
    sync.transfers[1]!.complete();
    sync.transfers[2]!.complete();
    await tester.pumpAndSettle();
    expect(find.text(t.bookCardWaiting), findsNothing);
    expect(find.text(t.bookCardRemaining('512 B')), findsNothing);
  });

  test('Error categories do not use server text, filenames or credentials', () {
    DioException http(int status) {
      final request = RequestOptions(path: '/private');
      return DioException(
          requestOptions: request,
          response: Response(requestOptions: request, statusCode: status));
    }

    for (final (error, expected) in <(Object, BookDownloadIssue)>[
      (http(401), BookDownloadIssue.access),
      (http(403), BookDownloadIssue.access),
      (http(404), BookDownloadIssue.missing),
      (http(503), BookDownloadIssue.server),
      (
        const SyncPreconditionFailedException('/private'),
        BookDownloadIssue.changed
      ),
      (const UnverifiedTextConversion(), BookDownloadIssue.conversion),
      (const FileSystemException('full'), BookDownloadIssue.storage),
      (
        const PathNotFoundException('/tmp/local', OSError('Missing')),
        BookDownloadIssue.storage
      ),
      (TimeoutException('timeout'), BookDownloadIssue.network),
      (const SocketException('offline'), BookDownloadIssue.network),
      (StateError('unexpected'), BookDownloadIssue.unknown),
    ]) {
      expect(BookDownloadIssue.classify(error), expected);
    }
    expect(downloadKey(_book(1), null),
        isNot(downloadKey(_book(1).copyWith(md5: 'new'), null)));
  });
}
