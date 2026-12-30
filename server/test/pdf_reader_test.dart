import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/book_text_extractor.dart';
import 'package:anx_cloud_server/storage/pdf_corrections.dart';
import 'package:anx_cloud_server/storage/pdf_tools.dart';
import 'package:anx_sync_core/pdf_ocr_geometry.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

import 'pdf_fixture.dart';

bool _has(String tool) {
  try {
    return Process.runSync(tool, ['-v']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

void main() {
  final available = _has('pdftotext') && _has('pdftoppm');
  late Directory dir;
  late File file;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('reader_pdf_');
    file = await File('${dir.path}/test.pdf').writeAsBytes(pdfFixture());
  });
  tearDown(() => dir.delete(recursive: true));
  test('PDF corrections replace whole pages without indexing historical crops',
      () async {
    Future<List<ExtractedPassage>> read(Map<int, String> edits) =>
        BookTextExtractor.extractFile(
            filePath: file.path,
            format: 'pdf',
            pdfText: PdfReadingText(corrections: edits, partialPages: {3}));
    final initial = await read({});
    expect(initial.first.body, contains('中文检索第三节'));
    expect(initial.first.locator, 'epubcfi(/6/4)');
    expect(initial.first.sectionTotal, 3);
    expect((await read({2: ' '})).first.body, contains('中文检索第三节'));
    final edited = await read({1: '扫描封面', 2: '订正', 3: '局部'});
    // The historical crop is retrievable in the editor only.
    expect(edited.map((item) => item.locator), [
      'epubcfi(/6/2)',
      'epubcfi(/6/4)',
      'epubcfi(/6/6)',
    ]);
    expect(edited.map((item) => item.sectionIndex), [0, 1, 2]);
    expect(edited.map((item) => item.sectionTotal), everyElement(3));
    expect(edited.first.body, '扫描封面');
    expect(edited[1].body, '订正');
    expect(edited[2].body, initial.last.body);
    expect(edited[2].body, contains('LOCAL READER'));
    expect(edited.last.body, isNot(contains('局部')));
  }, skip: available ? false : 'Install poppler-utils and poppler-data');
  test('local OCR only receives the crop and maps coordinates back to the page',
      () async {
    const area = [0.25, 0.125, 0.75, 0.375];
    final lines =
        await PdfTools.recognize(file.path, 3, area, localPpm: (ppm) async {
      final header = ascii.encode('P6\n720 480\n255\n');
      expect(ppm.take(header.length), header);
      expect(ppm.length, header.length + 720 * 480 * 3);
      return const [
        OcrLine(text: 'A', box: Rect.fromLTRB(0, 0, 1, 1), charBoxes: [
          Rect.fromLTRB(.25, .25, .75, .75),
        ])
      ];
    });
    expect(lines.single['box'], area);
    expect(lines.single['charBoxes'].single, [.375, .1875, .625, .3125]);
  }, skip: available ? false : 'Install poppler-utils');
  test('OCR has no implicit engine', () async {
    await expectLater(
        PdfTools.recognize(file.path, 3, null), throwsArgumentError);
  });
  test('PDF import, edits, conflict and deletion against temporary cloud',
      () async {
    final app = AnxCloudApp(dataDir: dir.path);
    final server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    addTearDown(() async {
      await server.close(force: true);
      await app.close();
    });
    final device =
        await app.auth.issueDeviceToken(deviceName: 'web-pdf', platform: 'web');
    final headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation
    };
    Uri url(String subpath) =>
        Uri.parse('http://127.0.0.1:${server.port}/api/$subpath');
    final raw = await file.readAsBytes();
    final digest = md5.convert(raw).toString();
    final id = sha256.convert(utf8.encode(digest)).toString();
    final key = Uri.encodeComponent('md5:$digest');
    final imported = await http.post(url('books/import'),
        headers: {...headers, 'x-filename': 'reader.pdf'}, body: raw);
    expect(imported.statusCode, 201, reason: imported.body);
    if (available) {
      expect(app.db.getBook('md5:$digest')?.coverSha256, isNotNull);
      final thumb =
          await http.get(url('pdf/$key/thumbnail/2'), headers: headers);
      expect(thumb.bodyBytes.take(2), [255, 216]);
    }
    final unsupported = await http.post(url('pdf/$key/ocr/2'),
        headers: headers, body: '{"engine":"local"}');
    expect(unsupported.statusCode, 400);
    expect(jsonDecode(unsupported.body)['error'], 'invalid_engine');
    Future<Map> list() async => jsonDecode(
        (await http.get(url('pdf/$key/corrections'), headers: headers))
            .body) as Map;
    expect((await list())['id'], id);
    final edit =
        url('reading-data/corrections/${Uri.encodeComponent('$id/1')}');
    Future<http.Response> put(String text, [String? version]) => http.put(edit,
        headers: {
          ...headers,
          if (version != null) 'x-anx-item-revision': version
        },
        body: jsonEncode({
          'data': {
            'lines': [
              {
                'text': text,
                'box': [0, 0, 1, 1]
              }
            ]
          }
        }));
    Future<List> search(String query, {bool all = false}) async {
      final result = await http.get(
          url('search?scope=passages&q=${Uri.encodeQueryComponent(query)}${all ? '' : '&bookKey=$key'}'),
          headers: headers);
      expect(result.statusCode, 200, reason: result.body);
      return jsonDecode(result.body)['hits'] as List;
    }

    if (available) {
      expect(await search('中文检索'), isEmpty);
      await app.fts.indexBookIfNeeded('md5:$digest');
      final native = await search('中文检索');
      expect(native.single['locator'], 'epubcfi(/6/4)');
    }
    final created = await put('初校');
    expect(created.statusCode, 200, reason: created.body);
    if (available) {
      expect(await search('初校'), isEmpty);
      await app.fts.indexBookIfNeeded('md5:$digest');
      expect((await search('初校')).single['locator'], 'epubcfi(/6/2)');
    }
    final version = (await list())['items'].single['revision'] as String;
    expect((await put('复校', version)).statusCode, 200);
    expect((await put('误覆盖', version)).statusCode, 409);
    if (available) {
      expect(await search('初校'), isEmpty);
      await app.fts.indexBookIfNeeded('md5:$digest');
      expect(
          (await search('复校', all: true)).single['locator'], 'epubcfi(/6/2)');
    }
    final latest = (await list())['items'].single;
    expect(latest['data']['lines'].single['text'], '复校');
    expect(
        (await http.delete(edit, headers: {
          ...headers,
          'x-anx-item-revision': latest['revision']
        }))
            .statusCode,
        200);
    expect((await list())['items'], isEmpty);
    if (available) {
      expect(await search('复校'), isEmpty);
      final many = pdfFixture(pages: 1200);
      final other = await http.post(url('books/import'),
          headers: {...headers, 'x-filename': 'many.pdf'}, body: many);
      expect(other.statusCode, 201);
      final watch = Stopwatch()..start();
      final first = await search('中文检索', all: true);
      expect(first, isEmpty);
      final build = app.fts.reindexLibrary();
      final firstMs = watch.elapsedMilliseconds;
      final samples = <int>[];
      do {
        final sw = Stopwatch()..start();
        final books = await http.get(url('books'), headers: headers);
        expect(books.statusCode, 200);
        samples.add(sw.elapsedMilliseconds);
        await Future<void>.delayed(const Duration(milliseconds: 10));
      } while (app.fts.getStatus()['indexing'] == true &&
          watch.elapsed.inSeconds < 25);
      await build;
      final all = await search('中文检索', all: true);
      expect(all.any((hit) => hit['sectionTotal'] == 1200), isTrue);
      samples.sort();
      print(
          '1200 pages, first response $firstMs ms (${first.length} hits), index and requery ${watch.elapsedMilliseconds} ms, ${samples.length} concurrent books requests, maximum ${samples.last} ms');
    }
  });
}
