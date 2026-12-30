import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/online/online_shelf.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _me = {
  'deviceId': 'desktop',
  'libraryId': 'fixture',
  'generation': 'test',
  'latestSeq': 3,
};

CloudBookListEntry _book(String key,
        {String? title,
        String author = 'Writer',
        String format = 'epub',
        String group = 'group:root',
        bool deleted = false,
        bool available = true,
        String? cover,
        int? read,
        String position = '',
        double progress = 0,
        int imported = 1}) =>
    CloudBookListEntry(
      serverSeq: 1,
      record: SyncBookRecord.fromJson({
        'bookKey': key,
        'title': title ?? key,
        'author': author,
        'groupKey': group,
        'isDeleted': deleted,
        'readingPercentage': progress,
        'lastReadPosition': position,
        'createTimeIso': DateTime.utc(2025, 1, imported).toIso8601String(),
        if (read != null)
          'lastReadAtIso': DateTime.utc(2025, 2, read).toIso8601String(),
        'progressUpdateTimeIso': DateTime.utc(2025, 1, 25).toIso8601String(),
      }),
      blob: CloudBookBlobInfo(
          bookKey: key,
          format: format,
          fileSha256: available ? 'edition' : null,
          coverSha256: cover),
    );

class _Client extends CloudSyncClient {
  _Client()
      : super(
            baseUrl: 'https://reader.invalid',
            token: 'test',
            deviceId: 'desktop',
            libraryId: 'fixture',
            generation: 'test',
            useCertificateTrust: false);

  Map<String, dynamic> preferences = {};
  List<SyncGroupRecord> groups = [];
  final covers = <(String, String)>[];
  final reply = Completer<Uint8List?>();
  Completer<Map<String, dynamic>>? pending;
  @override
  Future<Map<String, dynamic>> me({CancelToken? cancelToken}) async => _me;
  @override
  Future<Map<String, dynamic>> shelfPreferences() async =>
      pending?.future ?? preferences;
  @override
  Future<List<SyncGroupRecord>> listGroups() async => groups;
  @override
  Future<Uint8List?> coverThumbnail(String bookKey, String coverSha256) {
    covers.add((bookKey, coverSha256));
    return reply.future;
  }
}

Future<OnlineConnection> _visit(_Client client) async {
  final session = OnlineConnection(client, interval: Duration.zero);
  addTearDown(client.close);
  addTearDown(session.dispose);
  expect(await session.connect(), isTrue);
  return session;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final opened = <String>[];
  int managed = 0, refreshed = 0;
  setUp(() {
    opened.clear();
    managed = refreshed = 0;
  });
  Finder key(String id) => find.byKey(ValueKey('online-$id'));
  Future<L10n> mount(WidgetTester t, OnlineConnection connection,
      List<CloudBookListEntry> books,
      {double scale = 1}) async {
    await t.pumpWidget(MaterialApp(
        locale: const Locale('zh', 'CN'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!),
        home: Scaffold(
            body: OnlineShelf(
          connection: connection,
          books: books,
          onRefresh: () async {
            refreshed++;
          },
          onOpenBook: opened.add,
          onManage: () => managed++,
        ))));
    await t.pump();
    await t.pump(const Duration(milliseconds: 150));
    await t.pump();
    return L10n.of(t.element(find.byType(OnlineShelf)));
  }

  test(
      'authenticated shelf API decodes per-shelf orders and requests exact cover version',
      () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Uri>[];
    server.listen((request) async {
      requests.add(request.uri);
      expect(request.method, 'GET');
      expect(request.headers.value('Authorization'), 'Bearer test');
      expect(request.headers.value('X-Anx-Library'), 'fixture');
      expect(request.headers.value('X-Anx-Generation'), 'test');
      final response = request.response;
      response.headers.contentType = ContentType.json;
      if (request.uri.path == '/api/groups') {
        response.write(jsonEncode({
          'groups': [
            {
              'groupKey': 'group:fixture',
              'name': 'Only in this library',
              'shelf': 'mixed',
              'shelfOrders': '{"book":{"keys":["book:1"]}}'
            }
          ]
        }));
      } else if (request.uri.path == '/api/preferences/values/shelf') {
        response.write(jsonEncode({
          'values': {'webShelfHome': 'comic'},
          'conflicts': []
        }));
      } else if (request.uri.pathSegments.last == 'cover') {
        expect(request.uri.pathSegments[2], 'book:1');
        expect(request.uri.queryParameters['variant'], 'thumb');
        if (request.uri.queryParameters['v'] == 'changed') {
          response.statusCode = 409;
          response.write('{"error":"cover_changed"}');
        } else {
          response.headers.contentType = ContentType('image', 'png');
          response.add([1, 2, 3]);
        }
      } else {
        response.statusCode = 404;
      }
      await response.close();
    });
    final client = CloudSyncClient(
        baseUrl: 'http://127.0.0.1:${server.port}',
        token: 'test',
        deviceId: 'desktop',
        libraryId: 'fixture',
        generation: 'test',
        useCertificateTrust: false);
    addTearDown(client.close);
    final group = (await client.listGroups()).single;
    expect(group.name, 'Only in this library');
    expect(FolderOrder.keys(group.shelfOrders, null, 'book', ['book:1']),
        ['book:1']);
    expect((await client.shelfPreferences())['webShelfHome'], 'comic');
    expect(await client.coverThumbnail('book:1', 'current'), [1, 2, 3]);
    expect(await client.coverThumbnail('book:1', 'changed'), isNull);
    expect(requests[2].queryParameters['v'], 'current');
    expect(requests, hasLength(4));
  });

  testWidgets(
      'phone shows cloud home, mixed folder orders, search and current book only',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final client = _Client()
      ..preferences = {
        'webShelfHome': 'comic',
        'bookshelfFolderStyle': 'grid2x2'
      }
      ..groups = [
        SyncGroupRecord.fromJson({
          'groupKey': 'shared',
          'name': 'Mixed',
          'shelf': 'mixed',
          'manualOrder': jsonEncode(['one', 'two', 'comic1', 'comic2']),
          'shelfOrders': jsonEncode({
            'book': {
              'keys': ['two', 'deleted', 'one']
            },
            'comic': {
              'keys': ['comic2', 'comic1']
            },
          }),
        })
      ];
    final session = await _visit(client);
    final books = [
      _book('one', group: 'shared', read: 3, author: 'Needle', progress: .979),
      _book('two', group: 'shared', read: 1),
      _book('deleted', group: 'shared', deleted: true, read: 9),
      _book('comic1',
          format: 'CBZ',
          group: 'shared',
          read: 6,
          position: 'cbz:1:4:4:1000',
          progress: .8),
      _book('comic2',
          format: 'cbz',
          group: 'shared',
          read: 8,
          position: 'cbz:1:4:4:1000000',
          progress: 1),
      _book('missing', available: false, read: 5),
      _book('finished', progress: .98, read: 4),
    ];
    final l = await mount(t, session, books, scale: 1.5);
    expect(t.takeException(), isNull);
    expect(find.text(l.shelfComicContinue), findsOneWidget);
    expect(key('book-one'), findsNothing);
    Future<void> tap(Finder target) async {
      await t.ensureVisible(target);
      await t.pumpAndSettle();
      await t.tap(target);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    }

    await tap(key('resume'));
    expect(opened, ['comic1']);
    await tap(key('folder-shared'));
    expect(t.getTopLeft(key('book-comic2')).dx,
        lessThan(t.getTopLeft(key('book-comic1')).dx));
    await tap(key('shelf-book'));
    await tap(key('resume'));
    expect(opened.last, 'one');
    expect(find.textContaining('97%'), findsOneWidget);
    await tap(key('folder-shared'));
    expect(t.getTopLeft(key('book-two')).dx,
        lessThan(t.getTopLeft(key('book-one')).dx));
    expect(key('book-deleted'), findsNothing);
    expect(key('book-comic2'), findsNothing);
    await tap(key('book-two'));
    expect(opened.last, 'two');
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(key('folder-shared'), findsOneWidget);
    await t.drag(find.byType(CustomScrollView), const Offset(0, 480));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'nEEDle');
    await t.pumpAndSettle();
    expect(key('book-one'), findsOneWidget);
    expect(key('resume'), findsNothing);
    expect(key('folder-shared'), findsNothing);
    await t.enterText(find.byType(TextField), 'no results');
    await t.pumpAndSettle();
    expect(find.text(l.bookshelfNoMatches), findsOneWidget);
    await t.enterText(find.byType(TextField), '');
    await t.pumpAndSettle();
    await tap(key('book-missing'));
    expect(opened.last, 'two');
    expect(managed, 1);
    await t.drag(find.byType(CustomScrollView), const Offset(0, 480));
    await t.pumpAndSettle();
    await tap(find.byTooltip(l.onlineShelfManage));
    final before = refreshed;
    await tap(find.byTooltip(l.commonRefresh));
    expect(managed, 2);
    expect(refreshed, before + 1);
  });

  testWidgets('desktop refresh respects cloud sort, list and folder positions',
      (t) async {
    await t.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final client = _Client()
      ..groups = [
        SyncGroupRecord.fromJson({'groupKey': 'g', 'name': 'Cloud folder'})
      ]
      ..preferences = {
        'sortField': 'title',
        'sortOrder': 'ascending',
        'bookshelfListView': true
      };
    final visit = await _visit(client);
    final books = [
      _book('10', title: 'Volume 10', imported: 10, read: 1, progress: .2),
      _book('2',
          title: 'Volume 2',
          group: 'g',
          author: 'Z',
          imported: 2,
          progress: .6),
      _book('12', title: 'Volume 12', group: 'g', imported: 1, progress: .2)
    ];
    final l = await mount(t, visit, books);
    await t.tap(find.text(l.onlineShelfManage));
    expect(managed, 1);
    expect(key('resume'), findsNothing);
    expect(find.byType(SliverList), findsOneWidget);
    bool folderFirst() =>
        t.getTopLeft(key('folder-g')).dy < t.getTopLeft(key('book-10')).dy;
    expect(folderFirst(), isTrue);
    for (final (field, order, expected) in [
      ('author', 'ascending', false),
      ('progress', 'descending', true),
      ('importTime', 'descending', false),
      ('lastReadTime', 'descending', false),
    ]) {
      client.preferences = {
        'sortField': field,
        'sortOrder': order,
        'bookshelfListView': true
      };
      await mount(t, visit, [...books]);
      expect(folderFirst(), expected, reason: field);
    }
    client.preferences = {'bookCoverWidth': 190};
    await mount(t, visit, [...books]);
    expect(find.byType(SliverGrid), findsOneWidget);
    expect(t.getSize(key('book-10')).width, greaterThanOrEqualTo(190));
    expect(key('resume'), findsOneWidget);
    expect(t.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
      'fresh books replace removed titles before the new preferences arrive',
      (t) async {
    final client = _Client();
    final visit = await _visit(client);
    await mount(t, visit, [_book('removed')]);
    expect(key('book-removed'), findsOneWidget);
    client.pending = Completer();
    await mount(t, visit, [_book('added')]);
    expect(key('book-removed'), findsNothing);
    expect(key('book-added'), findsNothing);
    client.pending!.complete({'webShelfHome': 'comic'});
    await t.pumpAndSettle();
    // A home preference edited on another device applies on the next visit.
    expect(key('book-added'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'large shelves load visible covers, restore position and search all cloud books',
      (t) async {
    await t.binding.setSurfaceSize(const Size(390, 720));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final client = _Client()
      ..groups = [
        SyncGroupRecord.fromJson({'groupKey': 'folder', 'name': 'Fixture'})
      ]
      ..preferences = {
        'sortField': 'title',
        'sortOrder': 'ascending',
        'bookshelfListView': true
      };
    final books = List.generate(
        2500,
        (i) => _book('Item ${i + 1}',
            group: i == 16 ? 'folder' : 'group:root', cover: 'sha'));
    final visit = await _visit(client);
    await mount(t, visit, books);
    expect(client.covers.length, inInclusiveRange(1, 24));
    expect(key('book-Item 2500'), findsNothing);
    final scroll = find
        .descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable))
        .first;
    await t.scrollUntilVisible(key('folder-folder'), 300, scrollable: scroll);
    await t.pumpAndSettle();
    double top() => t.getTopLeft(key('folder-folder')).dy;
    final start = top();
    await t.tap(key('folder-folder'));
    await t.pumpAndSettle();
    expect(key('book-Item 17'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(top(), closeTo(start, 1));
    await mount(t, visit, [...books]);
    await t.pumpAndSettle();
    expect(top(), closeTo(start, 1));
    await t.drag(find.byType(CustomScrollView), const Offset(0, 2200));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'Item 2500');
    await t.pumpAndSettle();
    await t.tap(key('book-Item 2500'));
    expect(opened, ['Item 2500']);
    expect(client.covers.length, lessThan(96));
    expect(t.takeException(), isNull);
  });

  testWidgets('thumbnail requests are versioned and late visits cannot publish',
      (t) async {
    final client = _Client();
    final visit = await _visit(client);
    await mount(t, visit, [_book('same', cover: 'first', read: 3)]);
    expect(client.covers, [('same', 'first')]);
    await mount(t, visit, [_book('same', cover: 'second', read: 3)]);
    expect(client.covers.last, ('same', 'second'));
    client.pending = Completer();
    await mount(t, visit, [_book('old-library')]);
    final other = _Client();
    final newVisit = await _visit(other);
    await mount(
        t, newVisit, [_book('same', title: 'New library', cover: 'second')]);
    expect(other.covers, [('same', 'second')]);
    client.pending!.complete({'bookshelfListView': true});
    client.reply.complete(Uint8List(4));
    await t.pumpAndSettle();
    expect(key('book-old-library'), findsNothing);
    expect(find.byType(SliverList), findsNothing);
    expect(find.byType(Image), findsNothing);
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
    other.reply.complete(png);
    await t.pumpAndSettle();
    final image = t.widget<Image>(find.byType(Image));
    expect((image.image as MemoryImage).bytes, same(png));
    newVisit.disconnect();
    await t.tap(key('book-same'));
    expect(opened, isEmpty);
    expect(t.takeException(), isNull);
  });
}
