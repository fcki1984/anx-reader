import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:anx_cloud_server/import/text_source.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:anx_cloud_server/import/book_importer.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/service_vault.dart';
import 'package:anx_cloud_server/storage/library_backup.dart';
import 'package:anx_cloud_server/storage/pdf_corrections.dart';
import 'package:anx_cloud_server/storage/pdf_recognition.dart';
import 'package:anx_cloud_server/storage/pdf_review.dart';
import 'package:crypto/crypto.dart';
import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'pdf_fixture.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late String live, recovery, target;
  File member(String name) => File(p.join(recovery, name));
  setUp(() async {
    root = Directory.systemTemp.createTempSync('anx-full-backup-');
    live = p.join(root.path, 'live');
    recovery = p.join(root.path, 'snapshot');
    target = p.join(root.path, 'restored');
    app = AnxCloudApp(dataDir: live);
    final book = await BookImporter(app.db, app.blobStore, app.comics).add(
        fileName: 'book.epub',
        bytes: Uint8List.fromList(ZipEncoder().encode(Archive()
          ..addFile(ArchiveFile.string('mimetype', 'application/epub+zip'))
          ..addFile(ArchiveFile.string('chapter.xhtml', '<p>阅读样本</p>')))),
        device: 'browser');
    final key = book.book.record.bookKey;
    final stamp = app.db.nextServerHlc(nodeId: 'phone');
    const time = '2026-02-01T00:00:00Z';
    final assets = [
      for (final (kind, name) in [('font', 'test.ttf'), ('bgimg', 'test.jpg')])
        (
          name,
          await app.blobStore
              .putBytes(utf8.encode(name), kind: kind, originalFileName: name)
        )
    ];
    await app.db.writeTxn(() {
      for (final (name, blob) in assets) {
        app.db.registerBlob(blob);
        app.db.db.execute(
            'INSERT INTO assets_registry(kind, name, blob_sha256, created_at_ms) VALUES (?, ?, ?, ?)',
            [blob.kind, name, blob.sha256, stamp.wallTimeMs]);
      }
      app.db.upsertMergedNoteInTxn(
          SyncNoteRecord(
            noteKey: 'n',
            bookKey: key,
            cfi: 'epubcfi(/6/2!/4/2:0)',
            type: 'highlight',
            content: '阅读样本',
            chapter: '示例',
            color: '66CCFF',
            styleHlc: stamp,
            readerNote: '样本笔记',
            readerNoteHlc: stamp,
            createTimeIso: time,
            updateTimeIso: time,
            isDeleted: false,
            deleteHlc: HlcTimestamp.zero,
          ),
          sourceDevice: 'phone');
      app.db.putAiHistoryBundleInTxn(
        sourceDevice: 'phone',
        bundle: {
          'baseRevision': app.db.historyRevision,
          'conversations': [
            {
              'id': 'chat',
              'bookKey': key,
              'updatedAt': 100,
              'messages': [
                {
                  'type': 'human',
                  'content': {'type': 'text', 'content': '合成问题'}
                },
                {'type': 'ai', 'content': '合成回答'},
              ]
            }
          ]
        },
      );
    });
    await app.auth.setMasterPassword('synthetic only');
    await app.servicesConfig.updateConfig(incoming: {
      'tts': {'apiKey': 'synthetic-tts'}
    }, sourceDevice: 'admin');
  });
  tearDown(() async {
    await app.close();
    root.deleteSync(recursive: true);
  });
  test(
      'restore machine text and protected edits without reviving an obsolete source switch',
      () async {
    final bytes = pdfFixture();
    final added = await BookImporter(app.db, app.blobStore, app.comics)
        .add(fileName: '校对.pdf', bytes: bytes, device: 'browser');
    final key = added.book.record.bookKey;
    final hash = sha256.convert(bytes).toString();
    final ocr = PdfRecognition(app.db, key, hash);
    final draft = await app.db.writeTxn(() {
      final work = ocr.plan('', {
        'engine': 'rapid',
        'scope': 'test',
        'pages': [2],
        'total': 1,
        'preferOcr': true,
      });
      ocr.finish(
          work['revision'] as String,
          2,
          [
            {
              'text': '校对前',
              'box': [0.1, 0.1, 0.9, 0.3]
            }
          ],
          null);
      return PdfReview(ocr).draft(2, {
        'source': 'ocr:${ocr.state()['revision']}',
        'revision': '',
        'base': '校对前',
        'text': '未提交的修改',
        'choices': {},
      });
    });
    await LibraryBackup.create(app.db, recovery);
    await LibraryBackup.restore(recovery, target);
    final recovered = AnxCloudApp(dataDir: target);
    try {
      final restored = PdfRecognition(recovered.db, key, hash);
      expect(restored.current, isTrue);
      expect(restored.state().containsKey('preferOcr'), isFalse);
      final restoredText = PdfReadingText.read(
          recovered.db, key, hash, recovered.db.getBook(key)!.record.fileMd5);
      expect(restoredText.page(2, '原生文字'), '校对前');
      expect(restored.read(2)!['lines'][0]['text'], '校对前');
      expect(PdfReview(restored).read(2), draft);
      expect(restored.manifest()['protectedPages'], [2]);
    } finally {
      await recovered.close();
    }
  });
  test(
      'restore twice without original data, recover services and assets, revoke old sign-ins',
      () async {
    final text = utf8.encode('第一章 合成数据\n原文正文。\n第二章 对照\n测试。');
    final added = await BookImporter(app.db, app.blobStore, app.comics)
        .add(fileName: '原件.txt', bytes: text, device: 'browser');
    expect(added.added, isTrue);
    final device = await app.auth
        .issueDeviceToken(deviceName: 'phone', platform: 'android');
    await app.auth.createWebSession(deviceName: 'web', userAgent: 'test');
    final req = Request('GET', Uri.parse('http://localhost/'),
        headers: {'authorization': 'Bearer ${device.token}'});
    final id = app.db.libraryId;
    final generations = {app.db.generation};
    final seq = app.db.latestSeq;
    await LibraryBackup.create(app.db, recovery);
    expect(app.auth.authenticateRequest(req, touch: false), isNotNull);
    expect(member('manifest.json').readAsStringSync(),
        isNot(contains('synthetic-tts')));
    expect(member('db/anx_cloud.db').existsSync(), isTrue);
    await app.close();
    Directory(live).deleteSync(recursive: true);
    app = AnxCloudApp(dataDir: p.join(root.path, 'unused'));
    for (final dest in [target, '$target-b']) {
      await LibraryBackup.restore(recovery, dest);
      final next = AnxCloudApp(dataDir: dest);
      try {
        expect(next.db.libraryId, id);
        expect(generations.add(next.db.generation), isTrue);
        expect(next.db.latestSeq, seq);
        expect(next.auth.authenticateRequest(req, touch: false), isNull);
        expect(next.db.db.select('SELECT * FROM web_sessions'), isEmpty);
        expect(
            await next.auth
                .verifyMasterPassword('synthetic only', clientIp: '127.0.0.1'),
            isTrue);
        expect(next.servicesConfig.loadRawConfig()['tts']['apiKey'],
            'synthetic-tts');
        expect(next.db.getAiHistoryBundle()['conversations'], hasLength(1));
        expect(next.db.listBooks(), hasLength(2));
        final source = next.db.db
            .select('SELECT * FROM book_sources JOIN blobs USING(sha256)')
            .single;
        expect(source['filename'], '原件.txt');
        expect(
            File(next.blobStore.absolutePath(source['rel_path'] as String))
                .readAsBytesSync(),
            text);
        final readable = next.db.getBook(added.book.record.bookKey)!;
        expect(readable.format, 'epub');
        final copy = File(next.blobStore.absolutePath(next.db
            .getBlobBySha256(readable.fileSha256!)!['rel_path'] as String));
        expect(matchesTextSource(copy, md5.convert(text).toString()), isTrue);
        expect(matchesTextSource(copy, 'wrong edition'), isFalse);
        expect(next.db.listNotes(), hasLength(1));
        expect(
            next.db.db.select('SELECT * FROM assets_registry'), hasLength(2));
        final files = next.db.db.select('SELECT * FROM blobs');
        expect(files, hasLength(5));
        for (final row in files) {
          final f =
              File(next.blobStore.absolutePath(row['rel_path'] as String));
          expect(sha256.convert(f.readAsBytesSync()).toString(), row['sha256']);
        }
      } finally {
        await next.close();
      }
    }
  });
  test(
      'missing or wrong service key prevents recovery and never fabricates a new one',
      () async {
    const key = 'secrets/services.key';
    await LibraryBackup.create(app.db, recovery);
    final k = member(key)..deleteSync();
    await expectLater(
        LibraryBackup.restore(recovery, target), throwsFormatException);
    expect(k.existsSync(), isFalse);
    k.writeAsBytesSync(List.filled(32, 42));
    final manifest = member('manifest.json');
    final doc = jsonDecode(manifest.readAsStringSync());
    doc['files'][key]['sha256'] =
        sha256.convert(k.readAsBytesSync()).toString();
    manifest.writeAsStringSync(jsonEncode(doc));
    await expectLater(LibraryBackup.restore(recovery, target),
        throwsA(isA<ServiceKeyUnavailable>()));
    expect(Directory(target).existsSync(), isFalse);
    expect(root.listSync().where((d) => d.path.contains('.anx-staging-')),
        isEmpty);
  });
  test(
      'same-size damaged original, omitted manifest entry and missing source cannot pass',
      () async {
    await LibraryBackup.create(app.db, recovery);
    final manifest = member('manifest.json');
    final doc = jsonDecode(manifest.readAsStringSync());
    final String name = (doc['files'] as Map<String, dynamic>)
        .keys
        .firstWhere((s) => s.startsWith('blobs/book/'));
    final f = member(name);
    final bytes = f.readAsBytesSync();
    bytes[0] ^= 1;
    f.writeAsBytesSync(bytes);
    await expectLater(
        LibraryBackup.restore(recovery, target), throwsFormatException);
    doc['files'].remove(name);
    manifest.writeAsStringSync(jsonEncode(doc));
    await expectLater(
        LibraryBackup.restore(recovery, target), throwsFormatException);
    File(p.join(live, name)).deleteSync();
    await expectLater(
        LibraryBackup.create(app.db, target), throwsFormatException);
    expect(Directory(target).existsSync(), isFalse);
  });
  test('cannot overwrite live data or nest a new library inside the snapshot',
      () async {
    await LibraryBackup.create(app.db, recovery);
    await expectLater(LibraryBackup.restore(recovery, live), throwsStateError);
    await expectLater(
        LibraryBackup.restore(recovery, p.join(recovery, 'nested')),
        throwsStateError);
    await expectLater(LibraryBackup.create(app.db, recovery), throwsStateError);
    expect(app.db.listBooks(), hasLength(1));
  });
}
