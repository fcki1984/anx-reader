import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/db/cloud_database.dart';
import 'package:anx_cloud_server/import/book_importer.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:archive/archive.dart';
import 'package:image/image.dart' as img;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'pdf_fixture.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late Handler handle;
  late BookImporter importer;
  late String cookie;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('browser-files-');
    app = AnxCloudApp(dataDir: root.path);
    handle = app.buildHandler();
    importer = BookImporter(app.db, app.blobStore, app.comics);
    final web =
        await app.auth.createWebSession(deviceName: 'web', userAgent: 'test');
    cookie = app.auth
        .buildSetCookieHeader(web.sessionToken, isHttps: false)
        .split(';')
        .first;
  });
  tearDown(() async {
    await app.close();
    await root.delete(recursive: true);
  });

  Future<Response> send(String path,
      {String method = 'GET',
      String? etag,
      String? generation,
      String? library,
      bool web = true,
      bool marker = true,
      Map<String, String> headers = const {},
      Object? body}) async {
    final url = Uri.parse('http://127.0.0.1/api/$path');
    final request = Request(
        method,
        url.replace(queryParameters: {
          ...url.queryParameters,
          'libraryId': library ?? app.db.libraryId,
          'generation': generation ?? app.db.generation,
        }),
        headers: {
          if (web) 'cookie': cookie,
          if (etag != null) 'if-none-match': etag,
          if (method == 'POST') ...{
            if (marker) 'x-anx-client': 'web',
            'x-anx-library': app.db.libraryId,
            'x-anx-generation': app.db.generation,
          },
          ...headers,
        },
        body: body);
    return handle(request);
  }

  Future<Uint8List> bytes(Response response) async => (await response
          .read()
          .fold(BytesBuilder(), (out, data) => out..add(data)))
      .takeBytes();

  Future<Uint8List> reusable(String path) async {
    final first = await send(path);
    expect(first.statusCode, 200, reason: path);
    final data = await bytes(first);
    final etag = first.headers['etag'];
    expect(etag, isNotNull);
    final again = await send(path, etag: etag);
    expect(again.statusCode, 304, reason: path);
    expect(await bytes(again), isEmpty);
    for (final response in [first, again]) {
      expect(response.headers['cache-control'],
          'private, no-cache, must-revalidate, no-transform');
      expect(response.headers['vary'], contains('Cookie'));
      expect(response.headers['vary'], contains('Authorization'));
      expect(response.headers['content-security-policy'], contains('sandbox'));
    }
    for (final denied in [
      await send(path, etag: etag, web: false),
      await send(path, etag: etag, generation: 'previous'),
      await send(path, etag: etag, library: 'other'),
    ]) {
      expect(denied.statusCode, anyOf(401, 409));
      expect(denied.headers['cache-control'], contains('no-store'));
    }
    return data;
  }

  test(
      'converted books revalidate, while metadata, sync blobs, ranges and errors stay private',
      () async {
    final source = utf8.encode('第一章 合成文本\n转换后的阅读文件。');
    final book = (await importer.add(
            fileName: 'story.txt', bytes: source, device: 'local'))
        .book;
    final path = 'books/${Uri.encodeComponent(book.record.bookKey)}';
    final sha = book.fileSha256!;
    final file = '$path/file/story.epub?v=$sha';
    final data = await reusable(file);
    expect(data.take(2), [0x50, 0x4b]);
    expect(await reusable('$path/original'), source);
    final range = await send(file, headers: {'range': 'bytes=11-22'});
    expect(range.statusCode, 206);
    expect(await bytes(range), data.sublist(11, 23));
    expect(range.headers['cache-control'], contains('no-store'));
    for (final resource in [
      'books',
      path,
      'auth/me',
      'notes',
      'services/config',
      'blobs/$sha'
    ]) {
      final response = await send(resource);
      expect(response.statusCode, 200, reason: resource);
      expect(response.headers['cache-control'], contains('no-store'));
      await bytes(response);
    }
    expect((await send('$path/file?v=old', etag: '"$sha"')).statusCode, 409);
    final native = await app.auth
        .issueDeviceToken(deviceName: 'phone', platform: 'android');
    final raw = await send(file,
        web: false, headers: {'authorization': 'Bearer ${native.token}'});
    expect(raw.headers['cache-control'], contains('no-store'));
    expect(await bytes(raw), data);
  });

  test(
      'a replacement under the same book key cannot validate the previous edition',
      () async {
    Future<CloudBookRow> edition(String text) async => (await importer.add(
            fileName: 'story.txt', bytes: utf8.encode(text), device: 'local'))
        .book;
    final first = await edition('第一章 合成文本\n旧版本。');
    final second = await edition('第一章 合成文本\n新版本。');
    final path =
        'books/${Uri.encodeComponent(first.record.bookKey)}/file/story.epub';
    final prior = '$path?v=${first.fileSha256}';
    final previous = await reusable(prior);
    final replacement = await bytes(await send(
        'books/${Uri.encodeComponent(second.record.bookKey)}/file/story.epub?v=${second.fileSha256}'));
    expect(replacement, isNot(previous));
    await app.db.writeTxn(() {
      app.db.db.execute(
          'UPDATE books SET file_sha256=?,file_md5=? WHERE book_key=?',
          [second.fileSha256, second.record.fileMd5, first.record.bookKey]);
    });
    final stale = await send(prior, etag: '"${first.fileSha256}"');
    expect(stale.statusCode, 409);
    expect(stale.headers['cache-control'], contains('no-store'));
    expect(await reusable('$path?v=${second.fileSha256}'), replacement);
  });

  test(
      'same-name font and paper replacements invalidate their old edition, vectors never opt in',
      () async {
    for (final (kind, name) in [
      ('font', 'font.otf'),
      ('bgimg', 'paper.png'),
      ('vector', 'v.bin')
    ]) {
      final path = 'assets/$kind/$name';
      Future<String> put(int version) async {
        final response = await send('assets/$kind',
            method: 'POST',
            headers: {'x-filename': name},
            body: Uint8List.fromList([version, 2, 3]));
        expect(response.statusCode, 201);
        return (jsonDecode(await response.readAsString()) as Map)['sha256']
            as String;
      }

      final first = await put(1);
      if (kind == 'vector') {
        final response = await send(path);
        expect(response.headers['cache-control'], contains('no-store'));
        expect(await bytes(response), [1, 2, 3]);
        continue;
      }
      expect(await reusable('$path?v=$first'), [1, 2, 3]);
      final second = await put(2);
      expect((await send('$path?v=$first', etag: '"$first"')).statusCode, 409);
      final replaced = await send(path, etag: '"$first"');
      expect(replaced.statusCode, 200);
      expect(replaced.headers['etag'], '"$second"');
      expect(await bytes(replaced), [2, 2, 3]);
    }
  });

  test('only requested PDF blocks can be reused, including a short last block',
      () async {
    const size = 64 * 1024;
    final source = pdfFixture();
    final book = (await importer.add(
            fileName: 'paper.pdf', bytes: source, device: 'local'))
        .book;
    final key = Uri.encodeComponent(book.record.bookKey);
    final path = 'pdf/$key/block';
    final download = await send('books/$key/file');
    expect(download.headers['cache-control'], contains('no-store'));
    expect(await bytes(download), source);
    final sha = book.fileSha256!;
    final last = (source.length - 1) ~/ size;
    expect(await reusable('$path/0?v=$sha'), source.sublist(0, size));
    expect(await reusable('$path/$last?v=$sha'), source.sublist(last * size));
    final otherBlock = await send('$path/1?v=$sha', etag: '"$sha-0-$size"');
    expect(otherBlock.statusCode, 200);
    expect(await bytes(otherBlock), source.sublist(size, 2 * size));
    for (final index in ['-1', 'bad', '${last + 1}']) {
      expect((await send('$path/$index?v=$sha')).statusCode, 416);
    }
    for (final old in ['/0', '/0?v=old']) {
      expect((await send(path + old, etag: '"$sha-0-$size"')).statusCode, 409);
    }
  });

  test(
      'shelf derivatives, reading pages and comic thumbnails have independent validators',
      () async {
    final jpeg = img.encodeJpg(img.Image(width: 800, height: 1200));
    final archive = Archive()
      ..addFile(ArchiveFile('001.jpg', jpeg.length, jpeg));
    final book = (await importer.add(
            fileName: 'arc.cbz',
            bytes: Uint8List.fromList(ZipEncoder().encode(archive)),
            device: 'local'))
        .book;
    final key = Uri.encodeComponent(book.record.bookKey);
    final archiveDownload = await send('books/$key/original');
    expect(archiveDownload.headers['cache-control'], contains('no-store'));
    await bytes(archiveDownload);
    final cover = 'books/$key/cover';
    final thumbnail = '$cover?variant=thumb&v=${book.coverSha256}';
    final initialBlobCount =
        app.db.db.select('SELECT sha256 FROM blobs').length;
    final rendered = await reusable(thumbnail);
    final image = img.decodeJpg(rendered)!;
    expect([image.width, image.height], [320, 480]);
    expect(
        app.db.db.select('SELECT sha256 FROM blobs').length, initialBlobCount);
    expect(await bytes(await send(cover)), jpeg);
    expect((await send('$cover?variant=thumb&v=old')).statusCode, 409);
    final page = 'comics/$key/page/0?v=${book.fileSha256}';
    expect(await reusable('$page&variant=display'), jpeg);
    final strip = await reusable('$page&variant=thumb');
    expect(img.decodeJpg(strip)!.height, 200);
    final preview = await send('$page&variant=thumb');
    final original =
        await send('$page&variant=display', etag: preview.headers['etag']);
    expect(original.statusCode, 200);
    expect((await send('comics/$key/page/0?variant=display&v=old')).statusCode,
        409);
    expect((await send('comics/$key/manifest')).headers['cache-control'],
        contains('no-store'));
    final hits = await send('search?q=arc&scope=books');
    final hit = (jsonDecode(await hits.readAsString())['hits'] as List).single;
    expect(hit['coverSha256'], book.coverSha256);
  });

  test('comic lens reads only the versioned full scan, translation is retired',
      () async {
    final scan = img.Image(width: 128, height: 10000)
      ..setPixelRgb(17, 9900, 77, 51, 24);
    final original = img.encodePng(scan);
    final archive = Archive()..addFile(ArchiveFile.bytes('long.png', original));
    final book = (await importer.add(
            fileName: 'long.cbz',
            bytes: Uint8List.fromList(ZipEncoder().encode(archive)),
            device: 'local'))
        .book;
    final path = 'comics/${Uri.encodeComponent(book.record.bookKey)}';
    final page = '$path/page/0?v=${book.fileSha256}';
    final preview = await send('$page&variant=display');
    expect(img.decodeImage(await bytes(preview))!.height, 8192);
    final full =
        await send('$page&variant=original', etag: preview.headers['etag']);
    expect(full.statusCode, 200);
    expect(await bytes(full), original);
    expect(await reusable('$page&variant=original'), original);
    expect((await send('$path/page/0?v=old&variant=original')).statusCode, 409);
    expect((await send('comics/translation')).statusCode, 404);
    expect((await send('$path/translate/0', method: 'POST')).statusCode, 404);
  });

  test(
      'clearing HTTP cache keeps the authenticated browser and login is required for 304',
      () async {
    const clear = 'browser/cache/clear';
    expect((await send(clear, method: 'POST', marker: false)).statusCode, 403);
    final request = await send(clear, method: 'POST');
    expect(request.headers['clear-site-data'], '"cache"');
    expect(request.headers['set-cookie'], isNull);
    expect((await send('auth/me')).statusCode, 200);
    final logout = await send('auth/logout', method: 'POST');
    expect(logout.headers['clear-site-data'], '"cache"');
    expect((await send('assets/font/f.otf', etag: '"old"')).statusCode, 401);
    expect((await send(clear, method: 'POST')).statusCode, 401);
  });
}
