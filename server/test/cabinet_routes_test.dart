import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/library_backup.dart';
import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

import 'fixtures/shelf_fixture.dart' show comic;

typedef Json = Map<String, dynamic>;

void main() {
  late Directory root;
  late AnxCloudApp app;
  late Handler handler;
  late Map<String, String> headers;
  late int revision;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('anx-cabinet-');
    app = AnxCloudApp(dataDir: root.path);
    handler = app.buildHandler();
    final device =
        await app.auth.issueDeviceToken(deviceName: 'books', platform: 'web');
    headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
    revision = 0;
  });
  tearDown(() async {
    await app.close();
    await root.delete(recursive: true);
  });
  Future<Json> send(String method, String path,
      {Object? body, Map<String, String>? extra, int status = 200}) async {
    final res = await handler(Request(
        method, Uri.parse('http://localhost/api/$path'),
        headers: {...headers, ...?extra},
        body: body is Map ? jsonEncode(body) : body));
    final data = await res.readAsString();
    expect(res.statusCode, status, reason: '$method $path $data');
    return jsonDecode(data) as Json;
  }

  Future<Json> snapshot() async {
    final result = await send('GET', 'cabinets');
    revision = result['revision'];
    return result;
  }

  Future<Json> change(Json change, {int status = 200, int? previous}) async {
    final result = await send('POST', 'cabinets', status: status, body: {
      'revision': previous ?? revision,
      ...change,
    });
    if (status == 200) {
      expect(result['revision'], revision + 1);
      revision++;
    }
    return result;
  }

  Future<String> create(String name,
          {String view = 'book', List<String>? books}) async =>
      (await change({
        'action': 'createCabinet',
        'name': name,
        'shelf': view,
        'books': books
      }))['created'];
  Future<String> series(String id, String name, [List<String>? books]) async =>
      (await change({
        'action': 'createSeries',
        'cabinetId': id,
        'name': name,
        'books': books
      }))['created'];
  Future<Json> import(String name, List<int> data,
          {String? path, int status = 201, String? uploadId}) =>
      send(
          'POST',
          'books/import' +
              (path == null
                  ? ''
                  : '?groupKey=group%3Aroot&cabinetPath=${Uri.encodeQueryComponent(path)}'),
          body: data,
          status: status,
          extra: {
            'x-filename': Uri.encodeComponent(name),
            if (uploadId != null) ...{
              'x-anx-upload-id': uploadId,
              'x-anx-file-size': data.length.toString()
            },
          });
  Future<String> add(int index) async => (await import(
      'book$index.md', utf8.encode('# 合成书 $index\n\n合成正文。')))['bookKey'];
  Future<void> trash(String key, String action) async {
    final version = app.db.getBook(key)!.record.deleteHlc.encode();
    final data = await send('POST', 'books/trash', body: {
      'action': action,
      'books': {key: version}
    });
    expect(data['skipped'], 0);
  }

  Json assignment(String id, String book, String? place) =>
      {'cabinetId': id, 'bookKey': book, 'seriesId': place};
  Json byId(Json data, String id) =>
      (data['cabinets'] as List).singleWhere((r) => r['id'] == id);
  Future<void> restart() async {
    await app.close();
    app = AnxCloudApp(dataDir: root.path);
    handler = app.buildHandler();
  }

  test(
      'multi-membership, per-cabinet folders, manual order, restart and independent removal',
      () async {
    final a = await add(1), b = await add(2);
    final old = app.db.getBook(a)!.toApiJson();
    final seq = app.db.latestSeq;
    final one = await create('  A  ', books: [a, b]);
    final two = await create('B');
    final x = await series(one, '旅行', [a, b]);
    final y = await series(two, '旅行', [a]);
    final data = await change({
      'action': 'orderSeries',
      'cabinetId': one,
      'seriesId': x,
      'books': [b, a]
    });
    expect(byId(data, one)['name'], 'A');
    expect(byId(data, one)['places'], {a: x, b: x});
    expect(byId(data, one)['series'].first['order'], [b, a]);
    expect(byId(data, two)['places'], {a: y});
    expect(app.db.latestSeq, seq);
    await restart();
    final fresh = await snapshot();
    expect(fresh['cabinets'], data['cabinets']);
    await change({'action': 'renameCabinet', 'cabinetId': one, 'name': '研读'});
    await change({
      'action': 'renameSeries',
      'cabinetId': one,
      'seriesId': x,
      'name': '海岸'
    });
    final dissolved = await change(
        {'action': 'removeSeries', 'cabinetId': one, 'seriesId': x});
    expect(byId(dissolved, one)['places'], {a: '', b: ''});
    expect(byId(dissolved, two)['places'], {a: y});
    final removed = await change({'action': 'removeCabinet', 'cabinetId': two});
    expect(removed['cabinets'], hasLength(1));
    expect(byId(removed, one)['places'], {a: '', b: ''});
    expect(app.db.getBook(a)!.toApiJson(), old);
    expect(app.db.db.select('PRAGMA foreign_key_check'), isEmpty);
  });

  test(
      'atomic batches reject stale devices, duplicate names, cross-shelf books and foreign series',
      () async {
    final a = await add(1), b = await add(2);
    final comicBook = (await import('book.cbz', comic(1)))['bookKey'] as String;
    final c = await create('A');
    final other = await create('A', view: 'comic', books: [comicBook]);
    final f = await series(other, '漫画合集');
    for (final name in ['a', ' A ', '全部', '未分柜']) {
      final result = await change(
          {'action': 'createCabinet', 'name': name, 'shelf': 'book'},
          status: 409);
      expect(result['error'], 'cabinet_duplicate');
    }
    await change({
      'action': 'createSeries',
      'name': '不应创建',
      'cabinetId': c,
      'books': [a, comicBook]
    }, status: 409);
    final before = await snapshot();
    expect(byId(before, c)['series'], isEmpty);
    for (final invalid in [
      assignment(c, comicBook, ''),
      assignment(c, b, f),
      assignment(other, b, ''),
      assignment(c, 'missing', '')
    ]) {
      await change({
        'action': 'place',
        'changes': [assignment(c, a, ''), invalid]
      }, status: 409);
    }
    await change({
      'action': 'place',
      'changes': [assignment(c, a, ''), assignment(c, a, null)]
    }, status: 400);
    await change({'action': 'removeCabinet', 'cabinetId': c},
        status: 409, previous: revision - 1);
    expect(await snapshot(), before);
    final placed = await change({
      'action': 'place',
      'changes': [assignment(c, a, ''), assignment(other, comicBook, f)]
    });
    expect(byId(placed, c)['places'], {a: ''});
    expect(byId(placed, other)['places'], {comicBook: f});
  });

  test(
      'a temporarily removed volume keeps its slot while the other books are reordered',
      () async {
    final a = await add(1), b = await add(2), c = await add(3);
    final id = await create('书柜'), f = await series(id, '合集', [a, b, c]);
    Future<Json> sort(List<String> keys, {int status = 200}) => change({
          'action': 'orderSeries',
          'cabinetId': id,
          'seriesId': f,
          'books': keys
        }, status: status);
    await sort([a, b, c]);
    await trash(b, 'trash');
    await sort([c, b, a], status: 409);
    await sort([c, a]);
    await trash(b, 'restore');
    expect(byId(await snapshot(), id)['series'].first['order'], [c, b, a]);
    expect(byId(await sort([]), id)['series'].first['order'], isEmpty);
  });

  test(
      'trash retains memberships, dissolving while trashed changes only that cabinet, permanent deletion clears links',
      () async {
    final a = await add(1);
    final c = await create('书柜甲'), other = await create('书柜乙');
    final f = await series(c, '旅行', [a]);
    final y = await series(other, '山水', [a]);
    await trash(a, 'trash');
    await change({
      'action': 'place',
      'changes': [assignment(c, a, null)]
    }, status: 409);
    await change({'action': 'removeSeries', 'cabinetId': c, 'seriesId': f});
    await trash(a, 'restore');
    final data = await snapshot();
    expect(byId(data, c)['places'], {a: ''});
    expect(byId(data, other)['places'], {a: y});
    await trash(a, 'trash');
    await trash(a, 'expire');
    final expired = await snapshot();
    expect(byId(expired, c)['places'], isEmpty);
    expect(byId(expired, other)['places'], isEmpty);
    expect(await add(1), a);
    expect(await snapshot(), expired);
  });

  test(
      'web preferences persist with zero, a positive limit, independent shelf locations and explicit reset',
      () async {
    final c = await create('读过'), f = await series(c, '第一辑');
    for (final count in [0, 7, null]) {
      await send('PATCH', 'preferences/shelf', body: {
        'webShelfRecentCount': count,
        'webShelfCabinetMode': true,
        'webShelfBookCabinet': count == null ? null : '$c/$f',
        'webShelfComicCabinet': 'unfiled',
      });
      await restart();
      final values = (await send('GET', 'preferences/values/shelf'))['values'];
      expect(values['webShelfRecentCount'], count);
      expect(values['webShelfCabinetMode'], true);
      expect(values['webShelfBookCabinet'], count == null ? null : '$c/$f');
      expect(values['webShelfComicCabinet'], 'unfiled');
    }
    for (final invalid in [-1, 0.5, '8', true]) {
      await send('PATCH', 'preferences/shelf',
          body: {'webShelfRecentCount': invalid}, status: 400);
    }
  });

  test(
      'direct imports follow a pinned series, duplicates keep their own place, deleted and wrong-shelf targets fail',
      () async {
    final c = await create('全册'), f = await series(c, '第一辑');
    final bytes = utf8.encode('# 旅行\n\n合成');
    final result = await import('a.md', bytes,
        path: '$c/$f', uploadId: 'cabinet-upload-direct-1');
    final key = result['bookKey'];
    expect(byId(await snapshot(), c)['places'], {key: f});
    final duplicate = await import('a.md', bytes, path: c, status: 200);
    expect(duplicate['alreadyExists'], true);
    expect(byId(await snapshot(), c)['places'], {key: f});
    await import('bad.cbz', comic(3), path: c, status: 409);
    await change({'action': 'removeSeries', 'cabinetId': c, 'seriesId': f});
    await series(c, '第一辑');
    await import('b.md', utf8.encode('# 新书'), path: '$c/$f', status: 409);
    expect(app.db.listBooks(), hasLength(1));
  });

  test(
      'resumable import survives restart and rename, but not a same-name replacement',
      () async {
    final c = await create('A');
    final f = await series(c, '第一辑');
    final path = '$c/$f';
    for (final replace in [false, true]) {
      final data = utf8.encode('# 新书 $replace\n\n合成');
      final route = 'uploads/synthetic-cabinet-$replace';
      final meta = {
        'purpose': 'import',
        'groupKey': 'group:root',
        'cabinetPath': path,
        'fileName': 'b.md',
        'sizeBytes': data.length
      };
      await send('PUT', route, body: meta, status: 201);
      await send('PUT', '$route/parts/0',
          body: data,
          extra: {'x-anx-chunk-sha256': sha256.convert(data).toString()});
      await restart();
      await send('PUT', route, body: {...meta, 'cabinetPath': c}, status: 409);
      if (replace) {
        await change({'action': 'removeSeries', 'cabinetId': c, 'seriesId': f});
        await series(c, '第一辑');
      } else {
        await change({
          'action': 'renameSeries',
          'cabinetId': c,
          'seriesId': f,
          'name': '第二辑'
        });
      }
      await send('POST', '$route/commit', status: 202);
      Json result;
      do {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        result = await send('GET', route);
      } while (result['state'] == 'processing');
      if (replace) {
        expect(result['error'], 'group_changed');
        expect(app.db.listBooks(), hasLength(1));
      } else {
        expect(result['state'], 'completed', reason: result.toString());
        final key = result['result']['bookKey'];
        expect(byId(await snapshot(), c)['places'], {key: f});
      }
    }
  });
  test(
      'a removed destination during direct upload never promotes the temporary original',
      () async {
    final id = await create('在读', view: 'comic');
    final f = await series(id, '第一卷');
    final blobRoot = Directory(app.blobStore.blobsRoot);
    List<String> files() => blobRoot
        .listSync(recursive: true)
        .whereType<File>()
        .map((file) => file.path)
        .toList();
    final before = files();
    Stream<List<int>> chunks() async* {
      final bytes = comic(8);
      yield bytes.sublist(0, 64);
      await change({'action': 'removeSeries', 'cabinetId': id, 'seriesId': f});
      yield bytes.sublist(64);
    }

    final result = await send('POST', 'books/import?cabinetPath=$id%2F$f',
        status: 409, body: chunks(), extra: {'x-filename': 'reader.cbz'});
    expect(result['error'], 'group_changed');
    expect(app.db.listBooks(), isEmpty);
    expect(files(), unorderedEquals(before));
    expect(Directory(app.blobStore.tmpRoot).listSync(), isEmpty);
  });

  test(
      'upgrade from a library without cabinet tables and recover its new organisation into a fresh generation',
      () async {
    final a = await add(1);
    final b = await add(2);
    final classic = app.db.getBook(a)!.toApiJson();
    for (final table in ['shelf_places', 'shelf_series', 'shelf_cabinets']) {
      app.db.db.execute('DROP TABLE $table');
    }
    await restart();
    expect((await snapshot())['cabinets'], isEmpty);
    expect(app.db.getBook(a)!.toApiJson(), classic);
    final c = await create('第一柜', books: [a, b]);
    final f = await series(c, '第一辑', [b]);
    await create('第二柜', books: [b]);
    await send('PATCH', 'preferences/shelf', body: {
      'webShelfCabinetMode': true,
      'webShelfRecentCount': 5,
      'webShelfBookCabinet': '$c/$f'
    });
    final data = await snapshot();
    final backup = '${root.path}/backup', target = '${root.path}/restored';
    await LibraryBackup.create(app.db, backup);
    await LibraryBackup.restore(backup, target);
    final copy = AnxCloudApp(dataDir: target);
    try {
      expect(copy.db.generation, isNot(app.db.generation));
      final web = await copy.auth
          .issueDeviceToken(deviceName: 'fresh', platform: 'web');
      headers = {
        'authorization': 'Bearer ${web.token}',
        'x-anx-library': copy.db.libraryId,
        'x-anx-generation': copy.db.generation
      };
      handler = copy.buildHandler();
      expect(await snapshot(), data);
      final preferences =
          (await send('GET', 'preferences/values/shelf'))['values'];
      expect(preferences['webShelfCabinetMode'], true);
      expect(preferences['webShelfRecentCount'], 5);
      expect(preferences['webShelfBookCabinet'], '$c/$f');
      expect(copy.db.getBook(a)!.record.groupKey, classic['groupKey']);
    } finally {
      await copy.close();
    }
  });

  if (Platform.environment['ANX_CABINET_BROWSER'] == '1') {
    test('browser exercises cabinets against a temporary cloud library',
        () async {
      const password = 'temporary synthetic cabinet';
      await app.auth.setMasterPassword(password);
      final server = await shelf.serve(handler, '127.0.0.1', 0);
      try {
        final result = await Process.run('node', [
          '../scripts/cloud_browser_cabinets.mjs'
        ], environment: {
          'ANX_SYNTHETIC_PORT': '${server.port}',
          'ANX_SYNTHETIC_PASSWORD': password
        });
        print(result.stdout);
        expect(result.exitCode, 0, reason: result.stderr.toString());
      } finally {
        await server.close(force: true);
      }
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
}
