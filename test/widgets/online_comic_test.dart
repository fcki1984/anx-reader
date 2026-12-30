import 'dart:async';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/online/online_comic.dart';
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

typedef _Json = Map<String, dynamic>;

class _Client extends CloudSyncClient {
  _Client()
      : super(
            baseUrl: 'https://reader.invalid',
            token: 'test',
            deviceId: 'mobile',
            libraryId: 'fixture',
            generation: 'test',
            useCertificateTrust: false);
  String mode = 'rtl', layout = 'split';
  String position = 'cbz:1:2:4:500000';
  int count = 4;
  bool conflict = false, replaced = false;
  final turns = <_Json>[];
  final paths = <String>[];
  final patches = <_Json>[];
  int opens = 0;
  Completer<void>? waiting;
  @override
  Future<_Json> me({CancelToken? cancelToken}) async => {
        'deviceId': deviceId,
        'libraryId': libraryId,
        'generation': generation,
        'latestSeq': 4,
      };
  @override
  Future<CloudBookListEntry> lookupBook(String key) async => CloudBookListEntry(
      serverSeq: 4,
      record: SyncBookRecord.fromJson({
        'bookKey': key,
        'title': 'Cloud comic',
        'lastReadPosition': position,
        'readingPercentage': position.isEmpty ? 0 : .5,
      }),
      blob: CloudBookBlobInfo(
          bookKey: key,
          format: 'cbz',
          fileSha256: replaced ? 'replacement' : 'edition'));
  @override
  Future<Uint8List> onlineImage(String path) async {
    paths.add(path);
    final wide = mode != 'strip' && path.contains('/page/1?');
    return img.encodePng(img.Image(width: wide ? 250 : 70, height: 200));
  }

  @override
  Future<_Json> onlineJson(String method, String path,
      {_Json? data, Map<String, String>? headers}) async {
    if (path.endsWith('/manifest')) {
      return {
        'bookKey': 'id:a',
        'etag': '"cbz-manifest-edition"',
        'pageCount': count
      };
    }
    if (path.endsWith('comicPdf')) {
      if (method == 'PATCH') {
        patches.add(data!);
        mode = data['comicDefaultMode'];
      }
      return {
        'values': <String, dynamic>{'comicDefaultMode': mode},
        'conflicts': []
      };
    }
    if (path.endsWith('/preferences?sha=edition')) {
      if (method == 'PATCH') {
        patches.add(data!);
        layout = data['patch']['layout'];
      }
      return {
        'verified': true,
        'kind': 'comic',
        'revision': 'v1',
        'values': <String, dynamic>{'layout': layout}
      };
    }
    if (path.endsWith('/opened')) {
      opens++;
      return {'lastReadAtIso': data!['readAt']};
    }
    if (path.endsWith('/progress')) {
      turns.add(data!);
      await waiting?.future;
      position = conflict ? 'cbz:1:4:4:0' : data['lastReadPosition'];
      return {
        ...data,
        'bookKey': 'id:a',
        'lastReadPosition': position,
        'progressHlc': 'turn-${turns.length}'
      };
    }
    throw StateError(path);
  }
}

void main() {
  late _Client client;
  late OnlineConnection connection;
  late GlobalKey<OnlineComicState> key;
  int closed = 0;
  setUp(() async {
    client = _Client();
    connection = OnlineConnection(client, interval: Duration.zero);
    addTearDown(client.close);
    addTearDown(connection.dispose);
    expect(await connection.connect(), isTrue);
    key = GlobalKey<OnlineComicState>();
    closed = 0;
  });
  Future<void> waitFor(WidgetTester t, bool Function() ready) async {
    for (var i = 0; i < 100 && !ready(); i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 30));
    }
    expect(ready(), isTrue);
  }

  Future<void> mount(WidgetTester t, {bool defaults = false}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(400, 720);
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: defaults
            ? Scaffold(body: OnlineComicDefaults(connection: connection))
            : OnlineComic(
                key: key,
                bookKey: 'id:a',
                connection: connection,
                onClose: () => closed++)));
    if (defaults) {
      await t.pumpAndSettle();
    } else {
      await waitFor(t, () => client.opens == 1);
      await t.pump();
      expect(client.paths.first, contains('/api/comics/id%3Aa/page/'));
      expect(client.paths.first, endsWith('?v=edition&variant=display'));
    }
  }

  Future<void> turn(WidgetTester t, LogicalKeyboardKey key) async {
    await t.sendKeyEvent(key);
    await t.pump();
    await t.pump();
  }

  testWidgets(
      'RTL restores Web second half and saves both stops without local preferences',
      (t) async {
    await mount(t);
    final l = L10n.of(key.currentContext!);
    expect(client.paths.first, contains('/page/1?'));
    expect(client.turns, isEmpty);
    await t.tapAt(const Offset(200, 320));
    await t.pump(const Duration(milliseconds: 250));
    await t.pumpAndSettle();
    expect(find.textContaining(l.comicSecondHalf), findsOneWidget);
    expect(find.textContaining(l.comicHalfLocalOnly), findsNothing);
    await turn(t, LogicalKeyboardKey.arrowRight);
    expect(
        client.turns.single, containsPair('lastReadPosition', 'cbz:1:2:4:0'));
    expect(client.turns.single['readingPercentage'], .375);
    await turn(t, LogicalKeyboardKey.arrowLeft);
    expect(client.turns.last['lastReadPosition'], 'cbz:1:2:4:500000');
    expect(client.turns.last['readingPercentage'], .5);
    expect(client.turns.last['baseProgressHlc'], 'turn-1');
    expect(client.turns.last['fileSha256'], 'edition');
    await t.tap(find.byIcon(Icons.tune));
    await t.pumpAndSettle();
    await t.tap(find.text(l.comicPairedPages));
    await t.pumpAndSettle();
    expect(client.patches.single, {
      'patch': {'layout': 'pair'},
      'revision': 'v1'
    });
    expect(client.turns, hasLength(2));
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(closed, 1);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'a Web turn detected in a receipt stops the reader and further writes',
      (t) async {
    await mount(t);
    final l = L10n.of(key.currentContext!);
    client.conflict = true;
    await turn(t, LogicalKeyboardKey.arrowRight);
    await t.pumpAndSettle();
    expect(find.text(l.onlineReadingChanged), findsOneWidget);
    await turn(t, LogicalKeyboardKey.arrowRight);
    expect(client.turns, hasLength(1));
    expect(connection.online, isTrue);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a delayed receipt cannot flush another turn after reconnect',
      (t) async {
    await mount(t);
    final delayed = client.waiting = Completer<void>();
    await turn(t, LogicalKeyboardKey.arrowRight);
    await turn(t, LogicalKeyboardKey.arrowLeft);
    expect(client.turns, hasLength(1));
    connection.disconnect();
    await t.pumpWidget(const SizedBox.shrink());
    expect(await connection.connect(), isTrue);
    delayed.complete();
    await t.pump();
    expect(client.turns, hasLength(1));
    expect(connection.online, isTrue);
  });

  testWidgets(
      'strip restore and resize stay passive, then user scroll flushes on close',
      (t) async {
    client.mode = 'strip';
    client.position = 'cbz:1:2:4:250000';
    await mount(t);
    Future<void> settleImages() async {
      await t.pump();
      await waitFor(
          t,
          () => find
              .byType(CircularProgressIndicator, skipOffstage: false)
              .evaluate()
              .isEmpty);
      await t.pumpAndSettle();
    }

    t.view.physicalSize = const Size(420, 700);
    await settleImages();
    await t.pump(const Duration(milliseconds: 300));
    expect(client.turns, isEmpty);
    await t.dragFrom(const Offset(180, 400), const Offset(0, -180));
    await settleImages();
    await key.currentState!.finish();
    final last = client.turns.last;
    final saved = ComicProgress.parse(last['lastReadPosition']);
    expect(saved.page, 2);
    expect(saved.fraction, greaterThan(.25));
    expect(
        last['readingPercentage'], closeTo((1 + saved.fraction) / 4, .000001));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'an idle reader detects a replaced original on the next checkpoint',
      (t) async {
    await mount(t);
    final l = L10n.of(key.currentContext!);
    client.replaced = true;
    await t.pump(const Duration(seconds: 16));
    await t.pump();
    expect(find.text(l.onlineReadingChanged), findsOneWidget);
    expect(client.turns, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('both portraits must display to complete the final pair',
      (t) async {
    client.count = 5;
    client.layout = 'pair';
    client.position = 'cbz:1:4:5:0';
    await mount(t);
    expect(client.paths,
        containsAll([contains('/page/3?'), contains('/page/4?')]));
    expect(client.turns.single['lastReadPosition'], 'cbz:1:5:5:0');
    expect(client.turns.single['readingPercentage'], 1);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('one-page volume completes on first display', (t) async {
    client.count = 1;
    client.position = '';
    await mount(t);
    await key.currentState!.finish();
    expect(client.turns.single['lastReadPosition'], 'cbz:1:1:1:0');
    expect(client.turns.single['readingPercentage'], 1);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('library defaults only patch the explicitly changed cloud field',
      (t) async {
    await mount(t, defaults: true);
    final l = L10n.of(t.element(find.byType(OnlineComicDefaults)));
    await t.tap(find.text(l.comicReadStrip));
    await t.pumpAndSettle();
    expect(client.patches.single, {'comicDefaultMode': 'strip'});
    expect(client.opens, 0);
  });
}
