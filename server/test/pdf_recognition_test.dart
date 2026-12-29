import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/pdf_recognition.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

import 'pdf_fixture.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer listener;
  late Map<String, String> a, b;
  final bytes = pdfFixture();
  final digest = md5.convert(bytes).toString();
  final sha = sha256.convert(bytes).toString();
  final key = 'md5:$digest';
  final pdf = 'pdf/${Uri.encodeComponent(key)}';
  Uri api(String path) =>
      Uri.parse('http://127.0.0.1:${listener.port}/api/$path');
  late PdfRecognition store;
  Future<Map<String, String>> device(String label) async {
    final token =
        await app.auth.issueDeviceToken(deviceName: label, platform: 'web');
    return {
      'authorization': 'Bearer ${token.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation
    };
  }

  Future<http.Response> plan(String revision, Map? job, {String? version}) =>
      http.put(api('$pdf/recognition?sha=${version ?? sha}'),
          headers: a, body: jsonEncode({'revision': revision, 'job': job}));
  Future<Map> manifest() async {
    final result = await http.get(api('$pdf/corrections?sha=$sha'), headers: b);
    expect(result.statusCode, 200, reason: result.body);
    return jsonDecode(result.body)['recognition'];
  }

  Map<String, dynamic> job([String scope = 'service']) => {
        'engine': 'mineru',
        'scope': scope,
        'pages': [1, 2],
        'total': 2,
      };
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('reader_ocr_records_');
    app = AnxCloudApp(dataDir: dir.path);
    listener = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    a = await device('test-a');
    b = await device('test-b');
    expect(
        (await http.post(api('books/import'),
                headers: {...a, 'x-filename': 'reader.pdf'}, body: bytes))
            .statusCode,
        201);
    store = PdfRecognition(app.db, key, sha);
  });
  tearDown(() async {
    await listener.close(force: true);
    await app.close();
    await dir.delete(recursive: true);
  });

  test(
      'two devices share only the right original, preserve edits and a resumable plan',
      () async {
    expect(await manifest(), {'revision': '', 'pages': []});
    expect((await plan('', job(), version: 'next')).statusCode, 409);
    expect(
        (await http.get(api('$pdf/corrections?sha=next'), headers: b))
            .statusCode,
        409);
    for (final invalid in [
      {...job(), 'engine': 'local'},
      {
        ...job(),
        'pages': [1, 1]
      },
      {
        ...job(),
        'pages': [0]
      },
      {
        ...job(),
        'pages': [1],
        'area': {'left': 0, 'top': 0, 'right': 1, 'bottom': 1, 'pageNumber': 1}
      },
      {
        ...job(),
        'total': 1,
        'pages': [1],
        'area': {
          'left': 0,
          'top': 0,
          'right': 1.1,
          'bottom': 1,
          'pageNumber': 1
        }
      },
    ]) {
      expect((await plan('', invalid)).statusCode, 400);
    }
    final start = await plan('', job());
    expect(start.statusCode, 200, reason: start.body);
    final revision = jsonDecode(start.body)['revision'] as String;
    expect((await manifest())['job'], job());
    expect((await plan('', null)).statusCode, 409);
    final result = await app.db.writeTxn(() => store.finish(
        revision,
        1,
        [
          {
            'text': '预先识别',
            'box': [0, 0, 1, 1]
          }
        ],
        null));
    final next = result['work']['revision'];
    final records = await manifest();
    expect(records['job']['pages'], [2]);
    expect(records['pages'], [
      {'page': 1, 'revision': next}
    ]);
    expect(jsonEncode(records), isNot(contains('预先识别')));
    Future<http.Response> read(String rev) =>
        http.get(api('$pdf/recognition/1?sha=$sha&revision=$rev'), headers: b);
    expect((await read('obsolete')).statusCode, 409);
    expect((await read(next)).body, contains('预先识别'));
    final inventory = jsonDecode(
            (await http.get(api('pdf/recognition'), headers: b)).body)['books']
        as List;
    expect(inventory.single['pages'], 1);
    expect(inventory.single['bytes'], greaterThan(8));
    expect((await plan(revision, null)).statusCode, 409);
    await app.db.writeTxn(() {
      app.db.db.execute(
          'INSERT OR REPLACE INTO books SELECT * FROM books WHERE book_key=?',
          [key]);
    });
    expect((await read(next)).statusCode, 200);
    final id = sha256.convert(utf8.encode(digest)).toString();
    await app.db.writeTxn(() {
      final correction = ThoughtVersions.initial(
          app.db.nextServerHlc(nodeId: 'editor'),
          jsonEncode({
            'lines': [
              {
                'text': '人工校正',
                'box': [0.0, 0.0, 1.0, 1.0]
              }
            ]
          }));
      app.db.putReadingDataRecordsInTxn(
          kind: 'corrections',
          incomingRecords: {'$id/2': correction.toJson()},
          sourceDevice: 'editor');
    });
    final skipped = await app.db.writeTxn(() => store.finish(
        next,
        2,
        [
          {
            'text': '迟到的结果',
            'box': [0, 0, 1, 1]
          }
        ],
        null));
    expect(skipped['skipped'], true);
    expect(skipped['work']['job'], isNull);
    expect(store.read(2), isNull);
    Future<http.Response> clear(String rev, {bool confirm = true}) =>
        http.delete(api('$pdf/recognition?sha=$sha'),
            headers: b,
            body: jsonEncode({'revision': rev, 'confirm': confirm, 'page': 1}));
    expect((await clear(next)).statusCode, 409);
    final current = skipped['work']['revision'];
    expect((await clear(current, confirm: false)).statusCode, 400);
    expect((await clear(current)).statusCode, 200);
    expect((await manifest())['pages'], isEmpty);
    expect((await http.get(api('$pdf/corrections?sha=$sha'), headers: a)).body,
        contains('人工校正'));
    expect((await read(next)).statusCode, 409);
  });

  test(
      'changing the source and purging a book remove stale work, trash alone does not',
      () async {
    Future<void> seed() async {
      final revision = await app.db
          .writeTxn(() => store.plan('', job())['revision'] as String);
      await app.db.writeTxn(() => store.finish(revision, 1, [], null));
    }

    await seed();
    await app.db.writeTxn(() => app.db.db
        .execute('UPDATE books SET is_deleted=1 WHERE book_key=?', [key]));
    expect(
        (await http.get(api('$pdf/corrections?sha=$sha'), headers: a))
            .statusCode,
        404);
    expect(PdfRecognition.inventory(app.db), isEmpty);
    await app.db.writeTxn(() => app.db.db
        .execute('UPDATE books SET is_deleted=0 WHERE book_key=?', [key]));
    expect((await manifest())['pages'], hasLength(1));
    await app.db.writeTxn(() => app.db.db.execute(
        "UPDATE books SET file_sha256='next' WHERE book_key=?", [key]));
    expect(store.state(), {'revision': ''});
    expect(store.read(1), isNull);
    await app.db.writeTxn(() => app.db.db.execute(
        'UPDATE books SET file_sha256=? WHERE book_key=?', [sha, key]));
    await seed();
    await app.db.writeTxn(
        () => app.db.db.execute('DELETE FROM books WHERE book_key=?', [key]));
    expect(store.state(), {'revision': ''});
    expect(store.read(1), isNull);
  });

  test(
      'a crop preserves text outside, empty crops keep previous data and unfinished work',
      () async {
    final initial = await app.db.writeTxn(() => store.plan('', job()));
    const area = [0.0, 0.0, 0.5, 0.5];
    final first = await app.db.writeTxn(() => store.finish(
        initial['revision'],
        1,
        [
          {
            'text': 'outside',
            'box': [.6, .6, .7, .7]
          },
          {
            'text': 'inside',
            'box': [.1, .1, .2, .2]
          },
        ],
        null));
    final crop = {
      ...job(),
      'total': 1,
      'pages': [1],
      'area': {'left': 0, 'top': 0, 'right': .5, 'bottom': .5, 'pageNumber': 1}
    };
    final revision = await app.db.writeTxn(
        () => store.plan(first['work']['revision'], crop)['revision']);
    expect(() => store.checkPage(revision, 1, 'mineru', 'service', null),
        throwsA(isA<OcrChanged>()));
    expect(() => store.checkPage(revision, 1, 'vision', 'service', area),
        throwsA(isA<OcrChanged>()));
    await expectLater(
        app.db.writeTxn(() => store.finish(revision, 1, [], area)),
        throwsA(isA<EmptyOcrCrop>()));
    expect(store.state()['job'], crop);
    final updated = await app.db.writeTxn(() => store.finish(
        revision,
        1,
        [
          {
            'text': 'updated',
            'box': [.1, .1, .2, .2]
          },
        ],
        area));
    expect(updated['partial'], isNull);
    expect((updated['lines'] as List).map((line) => line['text']),
        ['updated', 'outside']);
  });

  var canRender = false;
  try {
    canRender = Process.runSync('pdftoppm', ['-v']).exitCode == 0;
  } on ProcessException {/* optional on CI */}
  test(
      'confirmed OCR commits before the response, lost reply never resends a paid page',
      () async {
    final remote = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => remote.close(force: true));
    var calls = 0;
    remote.listen((req) async {
      await req.drain<void>();
      calls++;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode([
        {
          'text': '合成结果',
          'bbox': [0, 0, 1000, 1000]
        }
      ]));
      await req.response.close();
    });
    final config = await http.put(api('services/config'),
        headers: a,
        body: jsonEncode({
          'mineru': {
            'baseUrl': 'http://127.0.0.1:${remote.port}/file_parse',
            'apiKey': 'fixture'
          }
        }));
    expect(config.statusCode, 200, reason: config.body);
    final provider = jsonDecode(
            (await http.get(api('pdf/engines'), headers: a)).body)['engines']
        .single;
    final scope = provider['scope'] as String;
    final start = await plan('', job(scope));
    final revision = jsonDecode(start.body)['revision'];
    expect(calls, 0);
    Future<http.Response> run(int page, String rev) => http.post(
        api('$pdf/ocr/$page'),
        headers: b,
        body: jsonEncode(
            {'sha': sha, 'scope': scope, 'engine': 'mineru', 'revision': rev}));
    expect((await run(3, revision)).statusCode, 409);
    expect(calls, 0);
    final first = await run(1, revision);
    expect(first.statusCode, 200, reason: first.body);
    expect(calls, 1);
    final resumed = await manifest();
    expect(resumed['job']['pages'], [2]);
    expect((await run(1, revision)).statusCode, 409);
    expect((await run(1, resumed['revision'])).statusCode, 409);
    expect(calls, 1);
    final second = await run(2, resumed['revision']);
    expect(second.statusCode, 200, reason: second.body);
    final done = await manifest();
    expect(done['job'], isNull);
    expect(done['pages'], hasLength(2));
    expect(calls, 2);
  }, skip: canRender ? false : 'Requires pdftoppm');
}
