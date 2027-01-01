import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/server.dart';
import 'package:archive/archive.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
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
  Uint8List epub(String text) {
    final archive = Archive();
    void add(String name, String content) {
      final bytes = utf8.encode(content);
      archive.addFile(
          ArchiveFile(name, bytes.length, bytes)..lastModTime = 1700000000);
    }

    add('META-INF/container.xml',
        '<container><rootfiles><rootfile full-path="book.opf"/></rootfiles></container>');
    add('book.opf',
        '<package><manifest><item id="a" href="a.xhtml"/></manifest><spine><itemref idref="a"/></spine></package>');
    add('a.xhtml', '<html><body>$text</body></html>');
    return Uint8List.fromList(ZipEncoder().encode(archive));
  }

  final original = epub('海上明月');
  final key = 'md5:${md5.convert(original)}';
  final path = 'books/$key/edition';
  Future<void> prepare({bool missing = false}) async {
    await seedShelf(app, count: 1);
    final db = app.db;
    final comic = db.getBook(comicKey(1))!;
    final blob = await app.blobStore
        .putBytes(original, kind: 'book', originalFileName: 'test.epub');
    final source = SyncBookRecord.fromJson({
      ...comic.record.toJson(),
      'bookKey': key,
      'fileMd5': blob.md5,
      'filePath': 'file/test.epub',
      'lastReadPosition': 'epubcfi(/6/2)'
    });
    await db.writeTxn(() {
      if (!missing) db.registerBlob(blob);
      db.upsertMergedBookInTxn(source,
          sourceDevice: 'fixture',
          coverSha256: comic.coverSha256,
          fileSha256: missing ? null : blob.sha256);
      for (final n in db.listNotes(bookKey: comic.record.bookKey)) {
        db.upsertMergedNoteInTxn(
            SyncNoteRecord.fromJson({
              ...n.record.toJson(),
              'noteKey': 'orig-${n.record.noteKey}',
              'bookKey': key,
              'cfi': 'epubcfi(/6/4)'
            }),
            sourceDevice: 'fixture');
      }
    });
  }

  Future<http.Response> inspect(List<int> bytes,
          {String name = 'book.epub', String? source, int? version}) =>
      http.post(url('books/${source ?? key}/edition/preview'),
          headers: {
            ...headers,
            'x-filename': Uri.encodeComponent(name),
            'x-anx-book-version':
                (version ?? app.db.getBook(source ?? key)!.serverSeq).toString()
          },
          body: bytes);
  Future<http.Response> finish(Map draft,
          {bool notes = false, bool progress = false}) =>
      send('POST', path, {
        'token': draft['token'],
        'copyNotes': notes,
        'copyProgress': progress
      });
  List<FileSystemEntity> temps() => Directory(app.blobStore.tmpRoot)
      .listSync()
      .where((f) => f.path.contains('.blob-edition-'))
      .toList();

  test(
      'preview checks identities, excludes comics, cancels and cleans up without changing the library',
      () async {
    await prepare();
    final seq = app.db.latestSeq;
    expect(data(await inspect(original))['relation'], 'same');
    for (final (name, reason) in [
      ('invalid.epub', 'edition_epub_unreadable'),
      ('invalid.txt', 'edition_txt_unreadable'),
      ('invalid.pdf', 'edition_pdf_unreadable'),
    ]) {
      final failed = await inspect([1, 2, 3], name: name);
      expect(failed.statusCode, 400);
      expect(data(failed)['error'], reason);
    }
    expect((await inspect(comic(3), name: 'test.cbz')).statusCode, 400);
    expect((await inspect(epub('新版'), source: comicKey(1))).statusCode, 409);
    expect((await inspect(epub('新版'), version: 0)).statusCode, 409);
    expect(temps(), isEmpty);
    final draft = data(await inspect(epub('新版')));
    expect(draft, containsPair('relation', 'new'));
    expect(draft['compatible'], true);
    expect(draft['noteCount'], 5);
    expect(draft['annotationCount'], 2);
    expect(temps(), hasLength(1));
    expect(
        (await send('POST', 'books/${comicKey(1)}/edition', draft)).statusCode,
        409);
    final other =
        await app.auth.issueDeviceToken(deviceName: 'other', platform: 'web');
    expect(
        (await http.post(url(path),
                headers: {...headers, 'authorization': 'Bearer ${other.token}'},
                body: jsonEncode(draft)))
            .statusCode,
        409);
    expect((await send('DELETE', path, draft)).statusCode, 200);
    expect((await finish(draft)).statusCode, 409);
    expect(temps(), isEmpty);
    expect(app.db.latestSeq, seq);
  });

  test(
      'saving a Markdown edition keeps literal UTF-8 bytes and does not inherit EPUB positions',
      () async {
    await prepare();
    final bytes = utf8.encode('# 合成书\n<section>原始文本</section>');
    final preview = data(await inspect(bytes, name: '原件.MD'));
    expect(preview['relation'], 'new');
    expect(preview['compatible'], false);
    final saved = await finish(preview);
    expect(saved.statusCode, 201);
    expect(data(saved)['format'], 'md');
    expect(data(saved)['fileSha256'], sha256.convert(bytes).toString());
    expect(data(saved)['lastReadPosition'], '');
    expect(app.db.getBook(key)!.format, 'epub');
  });

  test(
      'same missing file uses the original repair API, preserving metadata and notes',
      () async {
    await prepare(missing: true);
    final before = app.db.getBook(key)!;
    expect(data(await inspect(original))['relation'], 'repair');
    expect(temps(), isEmpty);
    final saved = await http.post(url('books/import?repairKey=$key'),
        headers: {...headers, 'x-filename': 'a.epub'}, body: original);
    expect(saved.statusCode, 201);
    final after = app.db.getBook(key)!;
    expect(after.fileSha256, isNotNull);
    expect(after.record.progressEquals(before.record), true);
    expect(after.noteCount, 5);
    expect(after.coverSha256, before.coverSha256);
    expect(app.db.listBooks(), hasLength(2));
  });

  test(
      'same extension saves a separate copy with selected progress or notes, preserves thoughts and conflicts',
      () async {
    await prepare();
    final db = app.db;
    final old = db.getBook(key)!;
    for (final (notes, progress) in [
      (true, true),
      (false, true),
      (true, false),
      (false, false)
    ]) {
      final bytes = epub('新版 $notes $progress');
      final draft = data(await inspect(bytes, name: '草木.EPUB'));
      final saved = await finish(draft, notes: notes, progress: progress);
      expect(saved.statusCode, 201, reason: saved.body);
      final newKey = data(saved)['bookKey'] as String;
      expect(newKey, 'md5:${md5.convert(bytes)}');
      final copy = db.getBook(newKey)!;
      expect(copy.record.title, '${old.record.title}（新版）');
      expect(copy.record.groupKey, old.record.groupKey);
      expect(copy.coverSha256, old.coverSha256);
      expect(copy.totalReadingSeconds, 0);
      expect(copy.noteCount, notes ? 5 : 0);
      expect(copy.conflictNoteCount, notes ? 1 : 0);
      expect(copy.record.readingPercentage, progress ? 0.6 : 0);
      expect(copy.record.lastReadPosition, progress ? 'epubcfi(/6/2)' : '');
      if (notes) {
        final ai = db
            .listNotes(bookKey: newKey)
            .singleWhere((r) => r.record.isAiThought)
            .record;
        expect(ai.referenceJson, db.getNote('orig-ai')!.record.referenceJson);
        expect(ai.replyTo, 'first');
        expect(ai.versions!.heads.length, 2);
        expect(ai.noteKey, isNot('orig-ai'));
      }
      expect((await send('GET', 'books/$newKey/original')).bodyBytes, bytes);
      expect(db.getBook(key)!.toApiJson(), old.toApiJson());
      expect((await send('GET', 'books/$key/original')).bodyBytes, original);
      expect(data(await inspect(bytes))['relation'], 'duplicate');
      expect((await finish(draft)).statusCode, 409);
    }
    expect(temps(), isEmpty);
  });

  test(
      'TXT, PDF and FB2 do not inherit EPUB locations even on a crafted request, preserve original bytes',
      () async {
    await prepare();
    for (final (name, bytes) in [
      ('book.txt', utf8.encode('第一章\n合成文本')),
      ('book.pdf', pdfFixture()),
      (
        'book.fb2',
        utf8.encode(
            '<FictionBook><body><section><p>合成</p></section></body></FictionBook>')
      )
    ]) {
      final preview = await inspect(bytes, name: name);
      expect(preview.statusCode, 200, reason: '$name: ${preview.body}');
      final rejected = data(preview);
      expect(rejected['compatible'], false, reason: rejected.toString());
      expect((await finish(rejected, notes: true, progress: true)).statusCode,
          400);
      final draft = data(await inspect(bytes, name: name));
      final saved = await finish(draft);
      expect(saved.statusCode, 201, reason: saved.body);
      final copy = app.db.getBook(data(saved)['bookKey'])!;
      expect(copy.record.lastReadPosition, '');
      expect(copy.noteCount, 0);
      expect(
          (await send('GET', 'books/${copy.record.bookKey}/original'))
              .bodyBytes,
          bytes);
      expect(data(await inspect(bytes, name: name))['relation'], 'duplicate');
    }
    expect(app.db.getBook(key)!.noteCount, 5);
    expect(temps(), isEmpty);
  });

  test(
      'notes, metadata, staged bytes and duplicate destinations are rechecked on confirmation',
      () async {
    await prepare();
    final db = app.db;
    final bytes = epub('目标');
    final notePreview = data(await inspect(bytes));
    await db.writeTxn(() {
      final old = db.getNote('orig-mark')!.record;
      db.upsertMergedNoteInTxn(
          old.withHistory(old.history.write(
              db.nextServerHlc(nodeId: 'other', observe: old.maxHlc), null)),
          sourceDevice: 'other');
    });
    expect(db.getBook(key)!.noteCount, 4);
    expect((await finish(notePreview, notes: true)).statusCode, 409);
    final metaPreview = data(await inspect(bytes));
    expect(
        (await send('PATCH', 'books/$key', {'title': '修改书名'})).statusCode, 200);
    expect((await finish(metaPreview)).statusCode, 409);
    final staged = data(await inspect(bytes));
    await File(temps().single.path).writeAsBytes(epub('篡改'));
    expect((await finish(staged)).statusCode, 409);
    expect(db.listBooks().length, 2);
    final a = data(await inspect(bytes));
    final b = data(await inspect(bytes));
    final saved = await finish(a, notes: true);
    expect(saved.statusCode, 201);
    expect(data(saved)['noteCount'], 4);
    expect((await finish(b)).statusCode, 409);
    final copy = data(saved)['bookKey'];
    expect((await send('DELETE', 'books/$copy')).statusCode, 200);
    expect(data(await inspect(bytes))['relation'], 'duplicate');
    expect(db.listBooks(), hasLength(2));
    expect(db.listBooks(includeDeleted: true).single.record.bookKey, copy);
    expect(temps(), isEmpty);
  });

  test('note key collision rolls back book, notes and sync records together',
      () async {
    await prepare();
    final db = app.db;
    await db.writeTxn(() {
      final n = db.getNote('orig-mark')!.record;
      db.upsertMergedNoteInTxn(
          SyncNoteRecord.fromJson({...n.toJson(), 'noteKey': 'old-alias'}),
          sourceDevice: 'fixture');
    });
    final seq = db.latestSeq;
    final draft = data(await inspect(epub('新版')));
    expect((await finish(draft, notes: true)).statusCode, 409);
    expect(db.listBooks().length, 2);
    expect(db.getBook(key)!.noteCount, 6);
    expect(db.latestSeq, seq);
    expect(temps(), isEmpty);
  });
}
