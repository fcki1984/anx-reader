import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/import/book_importer.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/library_gc.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart' show Request;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

import 'fixtures/shelf_fixture.dart';

void main() {
  late Directory root, inbox, dataDir;
  late AnxCloudApp app;
  late HttpServer server;
  late Map<String, String> headers;
  late bool stopped;
  Uri url(String route) =>
      Uri.parse('http://127.0.0.1:${server.port}/api/$route');

  Future<http.Response> post(String path, [Map? body]) =>
      http.post(url(path), headers: headers, body: jsonEncode(body ?? {}));

  Map data(http.Response r) => jsonDecode(utf8.decode(r.bodyBytes)) as Map;
  Future<Map> trash(String action, Map versions) async {
    final r = await post('books/trash', {'action': action, 'books': versions});
    expect(r.statusCode, 200);
    return data(r);
  }

  Future<void> stop() async {
    await server.close(force: true);
    await app.close();
    stopped = true;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('anx-shelf-management-');
    inbox = await Directory('${root.path}/import').create();
    dataDir = await Directory('${root.path}/library').create();
    app = AnxCloudApp(dataDir: dataDir.path, importDir: inbox.path);
    final dev =
        await app.auth.issueDeviceToken(deviceName: 'Shelf', platform: 'web');
    headers = {
      'authorization': 'Bearer ${dev.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation
    };
    server = await shelf_io.serve(app.buildHandler(), '127.0.0.1', 0);
    stopped = false;
  });
  tearDown(() async {
    if (!stopped) await stop();
    await root.delete(recursive: true);
  });
  test(
      'expire only the exact trashed selection and preserve notes and shared originals through GC',
      () async {
    await seedShelf(app, count: 4);
    final db = app.db,
        a = comicKey(1),
        b = comicKey(2),
        c = comicKey(3),
        d = comicKey(4);
    final file = await app.blobStore
        .putBytes(comic(1), kind: 'book', originalFileName: 'sample.cbz');
    final path = app.blobStore.absolutePath(file.relPath);
    await db.writeTxn(() {
      db.registerBlob(file);
      db.db.execute('UPDATE books SET file_sha256=? WHERE book_key IN (?,?)',
          [file.sha256, a, d]);
    });
    String version(String key) => db.getBook(key)!.record.deleteHlc.encode();
    final selected = {
      for (final k in [a, b, c]) k: version(k)
    };
    final trashed = (await trash('trash', selected))['versions'] as Map;
    expect(trashed.keys, unorderedEquals([a, b, c]));
    expect((await trash('trash', selected))['skipped'], 3);
    final restored =
        (await trash('restore', {b: trashed[b], c: trashed[c]}))['versions'];
    expect(restored.keys, unorderedEquals([b, c]));
    await trash('trash', {c: restored[c]});
    final expired = await trash('expire', trashed);
    expect(expired['skipped'], 2);
    expect((expired['versions'] as Map).keys, [a]);
    expect((await post('books/$a/restore')).statusCode, 410);
    expect((await trash('restore', {a: version(a)}))['skipped'], 1);
    expect((await trash('expire', {d: version(d)}))['skipped'], 1);
    expect(
        db
            .getBook(a)!
            .record
            .trashExpired(DateTime.now().millisecondsSinceEpoch),
        isTrue);
    expect(db.getBook(b)!.record.isDeleted, isFalse);
    expect(db.getBook(d)!.record.isDeleted, isFalse);
    expect(db.getNote('ai')!.record.history.pending, isTrue);
    final listed =
        data(await http.get(url('books?deleted=1'), headers: headers))['books']
            as List;
    expect(listed.single['bookKey'], c);
    expect(listed.single['daysLeft'], 30);
    await stop();
    final plan = await LibraryGc.run(dataDir.path);
    await LibraryGc.run(dataDir.path, confirm: plan['fingerprint'] as String);
    expect(File(path).readAsBytesSync(), comic(1));
    final after = AnxCloudApp(dataDir: dataDir.path);
    try {
      expect(after.db.getNote('ai')!.record.history.pending, isTrue);
      expect(after.db.getBook(d)!.fileSha256, file.sha256);
    } finally {
      await after.close();
    }
  });

  test('new folders accept one, many or no books and guard the full selection',
      () async {
    await seedShelf(app, count: 4);
    Map versions(Iterable<int> ids) => {
          for (final i in ids)
            comicKey(i): app.db.getBook(comicKey(i))!.record.metaHlc.encode()
        };
    final batch = versions([1, 2, 3]);
    expect(
        (await post('groups', {
          'name': 'bad',
          'books': {...batch, comicKey(3): 'stale'}
        }))
            .statusCode,
        409);
    expect(
        (await post('groups', {'name': 'empty', 'books': {}})).statusCode, 201);
    for (final books in [
      batch,
      versions([4])
    ]) {
      final result = await post(
          'groups', {'name': 'folder-${books.length}', 'books': books});
      expect(result.statusCode, 201);
      expect(
          app.db
              .listBooks(groupKey: data(result)['groupKey'])
              .map((b) => b.record.bookKey),
          unorderedEquals(books.keys));
    }
  });

  test(
      'only an expired reimport follows the new folder, preserving the edition',
      () async {
    await seedShelf(app, count: 1);
    final key = comicKey(1);
    final original = app.db.getBook(key)!.record;
    final destination =
        data(await post('groups', {'name': '新文件夹', 'shelf': 'comic'}))[
            'groupKey'] as String;
    expect(destination, isNot(original.groupKey));
    Future<Map> upload() async {
      final response = await http.post(
          url('books/import?groupKey=${Uri.encodeQueryComponent(destination)}'),
          headers: {...headers, 'x-filename': 'again.cbz'},
          body: comic(1));
      expect(response.statusCode, anyOf(200, 201), reason: response.body);
      return data(response);
    }

    final repaired = await upload();
    expect(repaired['repaired'], true);
    expect(repaired['groupKey'], original.groupKey);
    final duplicate = await upload();
    expect(duplicate['alreadyExists'], true);
    expect(duplicate['groupKey'], original.groupKey);
    final removed = await trash('trash', {key: duplicate['deleteHlc']});
    expect((await upload())['isDeleted'], true);
    expect((await trash('expire', removed['versions']))['skipped'], 0);
    // The target may have disappeared after the route checked it and before
    // the importer is ready to register the original.
    final importer = BookImporter(app.db, app.blobStore, app.comics);
    await expectLater(
        importer.add(
            fileName: 'again.cbz',
            device: 'fixture',
            bytes: comic(1),
            groupKey: 'gone'),
        throwsFormatException);
    expect(app.db.getBook(key)!.record.permanentlyDeleted, true);
    final imported = await upload();
    expect(imported['bookKey'], key);
    expect(imported['isDeleted'], false);
    expect(imported['groupKey'], destination);
    expect(app.db.listBooks().single.record.groupKey, destination);
    expect(imported['readingPercentage'], original.readingPercentage);
    expect(imported['title'], original.title);
    expect(app.db.getNote('ai')!.record.history.pending, true);
  });

  test('a removed repair target or folder is a conflict even mid-upload',
      () async {
    await seedShelf(app, count: 1);
    final key = comicKey(1);
    final original = app.db.getBook(key)!.record;
    final group = original.groupKey;
    final handler = app.buildHandler();
    List<String> files() => Directory(app.blobStore.blobsRoot)
        .listSync(recursive: true)
        .whereType<File>()
        .map((file) => file.path)
        .toList();
    final before = files();

    Future<void> check(int id, String query, String error,
        Future<void> Function() change) async {
      Stream<List<int>> chunks() async* {
        final bytes = comic(id);
        yield bytes.sublist(0, 64);
        await change();
        yield bytes.sublist(64);
      }

      final response = await handler(Request('POST', url('books/import?$query'),
          headers: {...headers, 'x-filename': 'sample.cbz'}, body: chunks()));
      expect(response.statusCode, 409);
      expect(jsonDecode(await response.readAsString())['error'], error);
      expect(files(), unorderedEquals(before));
      expect(Directory(app.blobStore.tmpRoot).listSync(), isEmpty);
    }

    await check(1, 'repairKey=$key', 'book_changed', () async {
      await trash('trash', {key: original.deleteHlc.encode()});
    });
    expect(app.db.getBook(key)!.record.isDeleted, isTrue);
    expect(app.db.getBook(key)!.fileSha256, isNull);
    await check(2, 'groupKey=$group', 'group_changed', () async {
      final result =
          await http.delete(url('groups/$group'), headers: headers, body: '{}');
      expect(result.statusCode, 200);
    });
    expect(app.db.getBook(comicKey(2)), isNull);
  });

  Future<File> ready(String name, List<int> bytes) async {
    final f = await File('${inbox.path}/$name').writeAsBytes(bytes);
    await f
        .setLastModified(DateTime.now().subtract(const Duration(minutes: 1)));
    return f;
  }

  Future<Map> scan() async =>
      {for (final x in data(await post('import/scan'))['items']) x['name']: x};

  test(
      'direct upload and selected scan retain Markdown bytes, extension, source and safe MIME',
      () async {
    for (final scanned in [false, true]) {
      for (final ext in ['MD', 'MarkDown']) {
        final title = '合成书-$scanned-$ext';
        final name = '$title.$ext';
        final bytes =
            utf8.encode('\uFEFF# $title\r\n<script>literal</script>\r\n末字🌕');
        final hash = sha256.convert(bytes).toString();
        final key = 'md5:${md5.convert(bytes)}';
        Future<http.Response> upload() async {
          if (scanned) return post('import/selected', (await scan())[name]);
          return http.post(url('books/import'),
              headers: {
                ...headers,
                'x-filename': Uri.encodeComponent(name),
                'content-type': 'text/html',
              },
              body: bytes);
        }

        if (scanned) await ready(name, bytes);
        final response = await upload();
        expect(response.statusCode, 201, reason: response.body);
        final saved = data(response);
        expect(saved['bookKey'], key);
        expect(saved['title'], title);
        expect(saved['format'], ext.toLowerCase());
        expect(saved['filePath'], 'file/$hash.${ext.toLowerCase()}');
        expect(saved['fileSha256'], hash);
        expect(app.db.getBlobBySha256(hash)!['mime_type'],
            'text/plain; charset=utf-8');
        expect(data(await upload())['alreadyExists'], isTrue);
        final prefs = await http.get(url('books/$key/preferences?sha=$hash'),
            headers: headers);
        expect(data(prefs)['verified'], isTrue);
        // A previous client might have recorded an active content type.
        app.db.db.execute(
            'UPDATE blobs SET mime_type=? WHERE sha256=?', ['text/html', hash]);
        if (scanned) {
          // Unrecognized extensions previously fell back to the EPUB label.
          app.db.db.execute(
              "UPDATE books SET format='epub' WHERE book_key=?", [key]);
        }
        for (final route in ['file/$hash.$ext?v=$hash', 'original']) {
          final served =
              await http.get(url('books/$key/$route'), headers: headers);
          expect(served.statusCode, 200);
          expect(served.headers['content-type'], 'text/plain; charset=utf-8');
          expect(served.headers['x-content-type-options'], 'nosniff');
          expect(served.headers['etag'], '"$hash"');
          expect(served.bodyBytes, bytes);
        }
        if (scanned)
          expect(File('${inbox.path}/$name').readAsBytesSync(), bytes);
      }
    }
    expect(app.db.listBooks(), hasLength(4));
    expect(app.db.db.select('SELECT * FROM book_sources'), isEmpty);
  });

  test('replacing a missing legacy raw TXT keeps its hash and original format',
      () async {
    final bytes = utf8.encode('原始 TXT 旧书');
    final key = 'md5:${md5.convert(bytes)}';
    final sha = sha256.convert(bytes).toString();
    await seedShelf(app, count: 1);
    final old = SyncBookRecord.fromJson({
      ...app.db.getBook(comicKey(1))!.record.toJson(),
      'bookKey': key,
      'fileMd5': md5.convert(bytes).toString(),
      'filePath': 'file/old.txt',
      'lastReadPosition': 'epubcfi(/6/4)',
      'groupKey': 'group:root',
    });
    await app.db.writeTxn(() {
      app.db.upsertMergedBookInTxn(old, sourceDevice: 'fixture');
    });
    final mismatch = await http.post(url('books/import?repairKey=$key'),
        headers: {...headers, 'x-filename': 'old.TXT'},
        body: utf8.encode('其他原文'));
    expect(mismatch.statusCode, 400);
    expect(app.db.getBook(key)!.fileSha256, isNull);
    final restored = await http.post(url('books/import?repairKey=$key'),
        headers: {...headers, 'x-filename': 'old.TXT'}, body: bytes);
    expect(restored.statusCode, 201, reason: restored.body);
    expect(data(restored)['format'], 'txt');
    expect(data(restored)['lastReadPosition'], 'epubcfi(/6/4)');
    expect(data(restored)['fileSha256'], sha);
    expect(data(restored)['filePath'], 'file/$sha.txt');
    expect((await http.get(url('books/$key/file'), headers: headers)).bodyBytes,
        bytes);
    expect(app.db.db.select('SELECT * FROM book_sources'), isEmpty);
  });

  test(
      'manual scan skips hidden, nested, temporary and linked files, checks versions, session, and sizes',
      () async {
    expect((await http.post(url('import/scan'))).statusCode, 401);
    expect(
        (await post(
                'import/selected', {'name': '../fake.epub', 'version': 'x'}))
            .statusCode,
        400);
    final f = await ready('A.CBZ', comic(1));
    await ready('empty.txt', []);
    await ready('.B.cbz', comic(2));
    await ready('~C.cbz', comic(3));
    await ready('D.tmp.cbz', comic(4));
    await ready('E.cbz.part', comic(5));
    await ready('F.cbr', comic(6));
    await Directory('${inbox.path}/sub').create();
    await ready('sub/G.cbz', comic(7));
    await Link('${inbox.path}/linked.cbz').create(f.path);
    final large =
        await File('${inbox.path}/big.txt').open(mode: FileMode.write);
    await large.truncate((32 << 20) + 1);
    await large.close();
    await File('${inbox.path}/big.txt')
        .setLastModified(DateTime.now().subtract(const Duration(minutes: 1)));
    await File('${inbox.path}/busy.txt').writeAsString('not finished');
    final entries = await scan();
    expect(entries.keys,
        unorderedEquals(['A.CBZ', 'empty.txt', 'big.txt', 'busy.txt']));
    expect(entries['busy.txt']['status'], 'writing');
    expect(entries['empty.txt']['status'], 'empty');
    expect(entries['big.txt']['status'], 'ready');
    final item = entries['A.CBZ'];
    final other =
        await app.auth.issueDeviceToken(deviceName: 'B', platform: 'web');
    final r = await http.post(url('import/selected'),
        headers: {...headers, 'authorization': 'Bearer ${other.token}'},
        body: jsonEncode(item));
    expect(r.statusCode, 409);
    await f.writeAsBytes(comic(5));
    expect((await post('import/selected', item)).statusCode, 409);
    await f.delete();
    await Link(f.path).create('${inbox.path}/.B.cbz');
    expect((await post('import/selected', item)).statusCode, 409);
    expect(app.db.listBooks(), isEmpty);
    expect(Directory(app.blobStore.tmpRoot).listSync(), isEmpty);
  });

  test(
      'scan copies only a selected original, preserves progress and skips duplicates and trash',
      () async {
    await seedShelf(app, count: 1);
    final f = await ready('原件.cbz', comic(1));
    await ready('书.txt', utf8.encode('第一章\n\n文字示例。'));
    final entries = await scan(), item = entries['原件.cbz'];
    final response = await post('import/selected', item);
    expect(response.statusCode, 201);
    expect(response.headers['server-timing'],
        matches(RegExp(r'receive;dur=\d+, process;dur=\d+')));
    expect(data(response)['readingPercentage'], .6);
    expect(data(response)['repaired'], true);
    expect(app.db.listBooks(), hasLength(1));
    expect(data(await post('import/selected', item))['alreadyExists'], isTrue);
    final key = comicKey(1);
    await http.delete(url('books/$key'), headers: headers);
    expect(data(await post('import/selected', item))['isDeleted'], isTrue);
    expect((await post('import/selected', entries['书.txt'])).statusCode, 201);
    expect(f.readAsBytesSync(), comic(1));
    await f.writeAsBytes(comic(3));
    expect(
        (await http.get(url('books/$key/original'), headers: headers))
            .bodyBytes,
        comic(1));
    expect(app.db.listBooks().single.format, 'epub');
  });
}
