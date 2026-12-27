import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/server.dart';
import 'package:archive/archive.dart';
import 'package:image/image.dart' as img;
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

import 'fixtures/shelf_fixture.dart';
import 'pdf_fixture.dart' show pdfFixture;

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer server;
  late Map<String, String> headers;
  Uri url(String route) =>
      Uri.parse('http://127.0.0.1:${server.port}/api/$route');
  Future<http.Response> send(String method, String path, [Map? body]) async {
    final r = http.Request(method, url(path))..headers.addAll(headers);
    if (body != null) r.bodyBytes = utf8.encode(jsonEncode(body));
    return http.Response.fromStream(await r.send());
  }

  Map data(http.Response r) => jsonDecode(utf8.decode(r.bodyBytes)) as Map;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('anx-shelf-test-');
    app = AnxCloudApp(dataDir: dir.path);
    final dev =
        await app.auth.issueDeviceToken(deviceName: 'Shelf', platform: 'web');
    headers = {
      'authorization': 'Bearer ${dev.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation
    };
    server = await shelf_io.serve(app.buildHandler(), '127.0.0.1', 0);
  });
  tearDown(() async {
    await server.close(force: true);
    await app.close();
    await dir.delete(recursive: true);
  });
  test(
      '14 missing comics stay visible, matching CBZ repairs without replacing metadata or progress',
      () async {
    await seedShelf(app);
    final key = comicKey(1), db = app.db;
    final old = db.getBook(key)!;
    expect(db.listBooks().where((b) => b.fileSha256 == null).length, 14);
    Future<http.Response> upload(int index, {bool repair = false}) =>
        http.post(url('books/import${repair ? '?repairKey=$key' : ''}'),
            headers: {...headers, 'x-filename': '1.cbz'}, body: comic(index));
    expect((await upload(99, repair: true)).statusCode, 400);
    expect(db.listBooks().length, 14);
    expect(db.getBook(key)!.fileSha256, isNull);
    expect(Directory(app.blobStore.tmpRoot).listSync(), isEmpty);
    expect((await upload(1)).statusCode, 201);
    expect((await upload(1, repair: true)).statusCode, 200);
    expect(db.listBooks().length, 14);
    final now = db.getBook(key)!;
    expect(now.fileSha256, isNotNull);
    expect(now.record.bookKey, key);
    expect(now.record.title, old.record.title);
    expect(now.record.groupKey, old.record.groupKey);
    expect(now.record.progressEquals(old.record), isTrue);
    expect(now.record.progressHlc, old.record.progressHlc);
    expect(now.record.coverPath, old.record.coverPath);
    expect(now.coverSha256, old.coverSha256);
    expect(now.noteCount, old.noteCount);
    expect((await send('GET', 'books/$key/original')).bodyBytes, comic(1));
    expect((await upload(99)).statusCode, 201);
    expect(db.listBooks().length, 15);
    expect(db.getBook(key)!.fileSha256, now.fileSha256);
  });
  test(
      'stale details fail, rename carries tags and order, trash does not leak into notes',
      () async {
    await seedShelf(app, count: 2);
    final db = app.db, key = comicKey(1);
    final original = db.getBook(key)!;
    final tag = data(await send('POST', 'tags', {'name': '历史'}))['tagKey'];
    final base = {
      'metaHlc': original.record.metaHlc.encode(),
      'title': '我的书',
      'description': '山野',
      'rating': 3.5,
      'addTags': [tag]
    };
    expect((await send('PATCH', 'books/$key', base)).statusCode, 200);
    expect(
        (await send('PATCH', 'books/$key', {...base, 'title': '过时标题'}))
            .statusCode,
        409);
    expect(
        (await send('PATCH', 'books/$key',
                {'title': '错误', 'coverJpeg': base64Encode(pixel)}))
            .statusCode,
        400);
    expect(db.getBook(key)!.record.title, '我的书');
    expect(db.getBook(key)!.record.description, '山野');
    expect(db.getBook(key)!.record.rating, 3.5);
    final next =
        data(await send('PATCH', 'tags/$tag', {'name': '山林'}))['tagKey'];
    expect(db.getBook(key)!.tagKeys, [next]);
    await send('DELETE', 'tags/$next');
    await send('POST', 'tags', {'name': '山林'});
    expect(db.getBook(key)!.tagKeys, isEmpty);
    final group = original.record.groupKey,
        order = jsonEncode([comicKey(2), key]);
    final folder =
        data(await send('PATCH', 'groups/$group', {'manualOrder': order}));
    expect(
        (await send('PATCH', 'groups/$group',
                {'manualOrder': '[]', 'hlc': 'stale'}))
            .statusCode,
        409);
    await send('DELETE', 'books/$key');
    expect(data(await send('GET', 'notes'))['notes'], isEmpty);
    final renamed = data(await send(
        'PATCH', 'groups/$group', {'name': '已购', 'hlc': folder['hlc']}));
    expect(renamed['manualOrder'], order);
    expect(db.getBook(key)!.record.groupKey, renamed['groupKey']);
    await send('DELETE', 'groups/${renamed['groupKey']}');
    await send('POST', 'books/$key/restore');
    expect(db.getBook(key)!.record.groupKey, 'group:root');
    expect(data(await send('GET', 'notes'))['notes'], hasLength(5));
  });
  test(
      'keep all conflict versions preserves AI identity, parent, source and is single-use',
      () async {
    await seedShelf(app, count: 1);
    final pending = app.db.getNote('ai')!;
    expect(pending.record.history.pending, isTrue);
    final body = {
      'keepAll': true,
      'serverSeq': pending.serverSeq,
      'readerNote': pending.record.readerNote,
      'revision': pending.record.history.primary.encode()
    };
    expect((await send('POST', 'notes/ai/resolve-conflict', body)).statusCode,
        200);
    expect((await send('POST', 'notes/ai/resolve-conflict', body)).statusCode,
        409);
    final ai =
        app.db.listNotes().map((n) => n.record).where((n) => n.isAiThought);
    expect(ai.map((n) => n.readerNote), unorderedEquals(['从溪水看时间', '从木桥看时间']));
    expect(
        ai.every((n) =>
            n.replyTo == 'first' &&
            n.referenceJson == pending.record.referenceJson &&
            !n.history.pending),
        isTrue);
  });
  test('a color-only edit preserves nested replies and unresolved versions',
      () async {
    await seedShelf(app, count: 1);
    expect(
        (await send('PUT', 'notes/root', {'color': 'FF0000'})).statusCode, 200);
    expect(app.db.getNote('root')!.record.readerNote, '水位为什么变了？');
    expect(
        (await send('PUT', 'notes/ai', {'readerNote': 'ignored'})).statusCode,
        409);
    expect(app.db.getNote('ai')!.record.history.pending, isTrue);
    expect(app.db.listNotes(), hasLength(5));
  });
  test('oversized plain text is rejected with no partial book', () async {
    final req = http.StreamedRequest('POST', url('books/import'))
      ..headers.addAll({...headers, 'x-filename': 'large.txt'});
    final response = req.send();
    final block = Uint8List(1024 * 1024);
    for (var i = 0; i < 32; i++) {
      req.sink.add(block);
      await Future<void>.delayed(Duration.zero);
    }
    req.sink.add([1]);
    await req.sink.close();
    expect((await response).statusCode, 413);
    expect(app.db.listBooks(), isEmpty);
    expect(Directory(app.blobStore.tmpRoot).listSync(), isEmpty);
  });
  test('64 MiB streamed upload, multipart metadata and aborted temp cleanup',
      () async {
    final r = http.StreamedRequest('POST', url('books/import'))
      ..headers.addAll({...headers, 'x-filename': 'large.fb2'});
    final response = r.send();
    final chunk = Uint8List(1024 * 1024)..fillRange(0, 1024 * 1024, 32);
    final first = Uint8List.fromList(chunk)
      ..setAll(0, ascii.encode('<FictionBook><body><section><p>Text'));
    final end = ascii.encode('</p></section></body></FictionBook>');
    final last = Uint8List.fromList(chunk)
      ..setAll(chunk.length - end.length, end);
    for (var i = 0; i < 64; i++) {
      r.sink.add(i == 0
          ? first
          : i == 63
              ? last
              : chunk);
      await Future<void>.delayed(Duration.zero);
    }
    await r.sink.close();
    final uploaded = await http.Response.fromStream(await response);
    expect(uploaded.statusCode, 201);
    expect(data(uploaded)['fileSizeBytes'], 64 * 1024 * 1024);
    final multi = http.MultipartRequest('POST', url('books/import'))
      ..headers.addAll(headers)
      ..fields['title'] = 'ignored'
      ..files.add(
          http.MultipartFile.fromBytes('book', comic(2), filename: '2.cbz'));
    final result = await http.Response.fromStream(await multi.send());
    expect(result.statusCode, 201);
    expect(data(result)['bookKey'], comicKey(2));
    final interrupted = Stream<List<int>>.fromFutures(
        [Future.value(chunk), Future.error(const HttpException('dropped'))]);
    await expectLater(
        app.blobStore
            .putStream(interrupted, kind: 'book', originalFileName: 'lost.fb2'),
        throwsA(isA<HttpException>()));
    expect(Directory(app.blobStore.tmpRoot).listSync(), isEmpty);
  });
  Future<void> checkRestore(String name, List<int> bytes) async {
    final custom = base64Encode(img.encodeJpg(img.Image(width: 8, height: 12)));
    if (name.endsWith('.cbz')) await seedShelf(app, count: 1);
    final imported = data(await http.post(url('books/import'),
        headers: {...headers, 'x-filename': name}, body: bytes));
    final key = imported['bookKey'];
    final original = imported['coverSha256'];
    expect(original, isNotNull, reason: name);
    final edited = data(await send('PATCH', 'books/$key',
        {'metaHlc': imported['metaHlc'], 'coverJpeg': custom, 'rating': 2.5}));
    expect(edited['coverSha256'], isNot(original));
    final restore = {
      'metaHlc': edited['metaHlc'],
      'restoreCover': true,
      'expectedFileSha256': edited['fileSha256'],
      'expectedCoverSha256': edited['coverSha256'],
      'title': 'Restored'
    };
    for (final field in [
      'metaHlc',
      'expectedFileSha256',
      'expectedCoverSha256'
    ]) {
      expect(
          (await send('PATCH', 'books/$key', {...restore, field: 'stale'}))
              .statusCode,
          409);
    }
    expect(
        (await send('PATCH', 'books/$key', {...restore, 'coverJpeg': custom}))
            .statusCode,
        400);
    expect(app.db.getBook(key)!.coverSha256, edited['coverSha256']);
    final saved = data(await send('PATCH', 'books/$key', restore));
    expect(saved['title'], 'Restored');
    expect(saved['rating'], 2.5);
    expect(saved['coverSha256'], original);
    for (final field in [
      'progressHlc',
      'lastReadPosition',
      'noteCount',
      'fileSha256'
    ]) {
      expect(saved[field], imported[field]);
    }
    expect((await send('PATCH', 'books/$key', restore)).statusCode, 409);
  }

  test(
      'restore original CBZ and EPUB covers, keep notes and reject stale edits',
      () async {
    final opf = utf8.encode(
        '<package><manifest><item id="cover" href="cover.png" properties="cover-image" media-type="image/png"/></manifest></package>');
    final epub = Archive()
      ..addFile(ArchiveFile('book.opf', opf.length, opf))
      ..addFile(ArchiveFile('cover.png', pixel.length, pixel));
    await checkRestore('a.cbz', comic(1));
    await checkRestore('a.epub', ZipEncoder().encode(epub));
  });
  test('restore PDF cover from its first page', () async {
    try {
      Process.runSync('pdftoppm', ['-v']);
    } on ProcessException {
      markTestSkipped('Install poppler-utils');
      return;
    }
    await checkRestore('a.pdf', pdfFixture());
  });
  test('missing or unreadable source never clears cover or changes details',
      () async {
    await seedShelf(app, count: 1);
    final imported = data(await http.post(url('books/import'),
        headers: {...headers, 'x-filename': 'empty.epub'},
        body: ZipEncoder().encode(Archive()
          ..addFile(ArchiveFile('book.opf', 10, ascii.encode('<package/>'))))));
    // An existing original can become unreadable after a successful import.
    final old = app.db.getBlobBySha256(imported['fileSha256'])!;
    await File(app.blobStore.absolutePath(old['rel_path'] as String))
        .writeAsString('bad file');
    for (final key in [comicKey(1), imported['bookKey']]) {
      final book = app.db.getBook(key)!;
      final r = await send('PATCH', 'books/$key', {
        'metaHlc': book.record.metaHlc.encode(),
        'title': 'must not change',
        'restoreCover': true,
        'expectedFileSha256': book.fileSha256,
        'expectedCoverSha256': book.coverSha256
      });
      expect(r.statusCode, 422);
      expect(app.db.getBook(key)!.toApiJson(), book.toApiJson());
    }
  });
  test(
      'pair drag commits both book moves or neither, tag count includes trash and rejects stale usage',
      () async {
    await seedShelf(app, count: 2);
    final a = comicKey(1), b = comicKey(2);
    final original = app.db.getBook(a)!.record;
    final books = {
      for (final key in [a, b])
        key: app.db.getBook(key)!.record.metaHlc.encode()
    };
    expect(
        (await send('POST', 'groups', {
          'name': '两本',
          'books': {...books, b: 'stale'}
        }))
            .statusCode,
        409);
    expect(app.db.getBook(a)!.record.groupKey, original.groupKey);
    expect(app.db.listGroups().where((g) => g.name == '两本'), isEmpty);
    final pair =
        data(await send('POST', 'groups', {'name': '两本', 'books': books}));
    for (final key in [a, b]) {
      expect(app.db.getBook(key)!.record.groupKey, pair['groupKey']);
    }
    expect(
        (await send('POST', 'groups', {'name': '两本', 'books': books}))
            .statusCode,
        409);
    final expected = {
      'checkMembers': true,
      'hlc': pair['hlc'],
      'manualOrder': jsonEncode([b, a])
    };
    final route = 'groups/${pair['groupKey']}';
    final sorted = data(await send('PATCH', route, expected));
    expect(sorted['manualOrder'], jsonEncode([b, a]));
    await send('PATCH', 'books/$b', {'groupKey': 'group:root'});
    expect(
        (await send('PATCH', route, {...expected, 'hlc': sorted['hlc']}))
            .statusCode,
        409);
    final tag = data(await send('POST', 'tags', {'name': '山林'}))['tagKey'];
    Future<Map> usage() async =>
        (data(await send('GET', 'tags'))['tags'] as List).single as Map;
    await send('PATCH', 'books/$a', {
      'addTags': [tag]
    });
    final first = await usage();
    expect(first['bookCount'], 1);
    await send('DELETE', 'books/$a');
    await send('PATCH', 'books/$b', {
      'addTags': [tag]
    });
    expect((await send('DELETE', 'tags/$tag', first)).statusCode, 409);
    final after = await usage();
    expect(after['bookCount'], 2);
    expect((await send('DELETE', 'tags/$tag', after)).statusCode, 200);
    expect(app.db.getBook(a)!.tagKeys, isEmpty);
    expect(app.db.getBook(b)!.tagKeys, isEmpty);
  });
}
