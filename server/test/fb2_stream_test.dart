import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/import/book_importer.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/book_text_extractor.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  setUp(() async => root = await Directory.systemTemp.createTemp('fb2-'));
  tearDown(() async => root.delete(recursive: true));

  Future<File> file(String name, List<int> data) =>
      File(p.join(root.path, name)).writeAsBytes(data);
  Future<void> invalid(File doc, String format) async {
    await expectLater(
        BookImporter.validateDocument(doc, '.$format'), throwsFormatException);
    String? error;
    final rows = await BookTextExtractor.passages(
        filePath: doc.path,
        format: format,
        onError: (reason) => error = reason).toList();
    expect(rows, isEmpty);
    expect(error, 'format');
  }

  test(
      'FB2 validates closing markup, charset and ZIP CRC before sending any passage',
      () async {
    const start = '<FictionBook><body><section><p>未验证正文</p></section></body>';
    const valid = '$start</FictionBook>';
    final lateFailure = '$start<binary>${'a' * (5 << 20)}</binary>';
    for (final data in [
      utf8.encode(lateFailure),
      utf8.encode(valid.replaceAll('未验证正文', '&missing;')),
      utf8.encode(valid.replaceFirst('<p>', '<p id=noquotes>')),
      utf8.encode(valid.replaceAll('未验证正文', '\x00')),
      [...utf8.encode(start), 255, ...ascii.encode('</FictionBook>')],
    ]) {
      await invalid(await file('bad.fb2', data), 'fb2');
    }
    List<int> zip(String xml) => ZipEncoder().encode(Archive()
      ..addFile(ArchiveFile.string('inner/volume.FB2', xml))
      ..addFile(ArchiveFile.string('other.fb2', valid)));
    await invalid(await file('late.fb2.zip', zip(lateFailure)), 'fb2.zip');
    for (final field in [16, 20, 24]) {
      final data = zip(valid);
      final pos = latin1.decode(data).indexOf('PK\x01\x02');
      data[pos + field] ^= 1;
      await invalid(await file('bad.fb2.zip', data), 'fb2.zip');
    }
    await invalid(
        await file('missing.fb2.zip', zip(valid).sublist(0, 30)), 'fb2.zip');
  });

  test(
      'FB2 handles entity and UTF-8 boundaries, CDATA and many nested sections',
      () async {
    const head =
        '<!DOCTYPE FictionBook [<!ENTITY town "河畔">]><FictionBook><body>';
    final start = '$head${'<section>' * 155}<title><p>第壹章</p></title><p>';
    final padding = 'a' * (65535 - utf8.encode(start).length);
    final xml = '$start$padding&amp;&town;&#x661F;🏮<![CDATA[远洋]]></p>'
        '${'</section>' * 155}${'<section><p>续</p></section>' * 10001}</body></FictionBook>';
    final doc = await file('long.fb2', utf8.encode(xml));
    await BookImporter.validateDocument(doc, '.fb2');
    final rows =
        await BookTextExtractor.extractFile(filePath: doc.path, format: 'fb2');
    expect(rows.last.sectionIndex, 10001);
    expect(rows.first.sectionTotal, 10002);
    expect(rows.first.chapter, '第壹章');
    expect(rows.where((r) => r.sectionIndex == 0).map((r) => r.body).join(),
        '$padding&河畔星🏮远洋');
    expect(rows[1].continuesPrevious, isTrue);
    expect(rows.last.continuesPrevious, isFalse);
  });

  final dir = Platform.environment['ANX_TEST_FB2'];
  if (dir != null) {
    test(
        'large FB2 import, ZIP edition confirmation, damaged edition and exact originals',
        () async {
      final app = AnxCloudApp(dataDir: root.path);
      addTearDown(app.close);
      final login = await app.auth
          .createWebSession(deviceName: 'test', userAgent: 'test');
      final handler = app.buildHandler();
      Future<Response> send(String path,
          {File? source, Map? json, int? version, int status = 200}) async {
        final response = await handler(Request(
            source == null && json == null ? 'GET' : 'POST',
            Uri.parse('http://localhost/api/$path'),
            headers: {
              'cookie': 'anx_session=${login.sessionToken}',
              'x-anx-client': 'web',
              'x-anx-device': login.deviceId,
              'x-anx-library': app.db.libraryId,
              'x-anx-generation': app.db.generation,
              if (source != null) 'x-filename': p.basename(source.path),
              if (version != null) 'x-anx-book-version': '$version'
            },
            body: source != null
                ? source.openRead()
                : json == null
                    ? null
                    : jsonEncode(json)));
        expect(response.statusCode, status, reason: path);
        return response;
      }

      final raw = File(p.join(dir, 'Voyage.fb2'));
      final zip = File(p.join(dir, 'Voyage-next.fb2.zip'));
      final broken = File(p.join(dir, 'Broken.fb2.zip'));
      await send('books/import', source: broken, status: 400);
      expect(app.db.listBooks(), isEmpty);
      final old = jsonDecode(
          await (await send('books/import', source: raw, status: 201))
              .readAsString());
      final path = "books/${old['bookKey']}/edition";
      await send('$path/preview',
          source: broken, version: old['serverSeq'], status: 400);
      final preview = jsonDecode(await (await send('$path/preview',
              source: zip, version: old['serverSeq']))
          .readAsString());
      expect(preview['relation'], 'new');
      expect(app.db.listBooks(), hasLength(1));
      await send(path, status: 201, json: {
        'token': preview['token'],
        'copyNotes': false,
        'copyProgress': false
      });
      expect(app.db.listBooks(), hasLength(2));
      await app.fts.reindexLibrary();
      for (final (marker, source) in [('深层定位甲', raw), ('深层定位乙', zip)]) {
        final hit = app.fts.search(query: marker).single;
        final original = await send('books/${hit.bookKey}/original');
        final hash = await sha256.bind(original.read()).first;
        expect(hash, await sha256.bind(source.openRead()).first);
        expect(hit.chapter, '潮汐');
        expect(hit.preview, contains('前文 & 星 远洋'));
        print(
            '$marker, ${source.lengthSync()} bytes, SHA-256 $hash, ${hit.chapter}');
      }
      expect(app.fts.search(query: 'not-in-index'), isEmpty);
      expect(app.fts.getStatus()['limitedBooks'], 0);
    }, timeout: const Timeout(Duration(seconds: 120)));
  }
}
