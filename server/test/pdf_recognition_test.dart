import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/pdf_recognition.dart';
import 'package:anx_cloud_server/storage/pdf_review.dart';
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
  final id = sha256.convert(utf8.encode(digest)).toString();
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
  String currentRevision() => store.state()['revision'] as String;

  List<Map<String, dynamic>> lines(String text) => [
        {
          'text': text,
          'box': [0.0, 0.0, 1.0, 1.0]
        }
      ];

  Future<Map<String, dynamic>> start(List<int> pages,
      {int? total, bool batch = false}) {
    final request = PdfRecognition.validateJob({
      ...job(),
      'pages': pages,
      'total': total ?? pages.length,
      'batch': batch,
    });
    return app.db.writeTxn(() => store.plan(currentRevision(), request));
  }

  Future<Map<String, dynamic>> finish(int page, String text) => app.db
      .writeTxn(() => store.finish(currentRevision(), page, lines(text), null));

  Future<Map<String, dynamic>> clearPage(int? page) =>
      app.db.writeTxn(() => store.clear(currentRevision(), page));

  Future<http.Response> setPreference(String revision, Object prefer,
          {Map<String, dynamic> extra = const {}}) =>
      http.put(api('$pdf/recognition?sha=$sha'),
          headers: b,
          body: jsonEncode(
              {'revision': revision, 'preferOcr': prefer, ...extra}));

  Future<void> legacyDraft(int page, {String? version}) => app.db.writeTxn(() =>
      app.db.db.execute('''
        INSERT INTO web_state(state_key,state_value,revision) VALUES(?,?,1)
      ''', [
        'draft.${jsonEncode(['pdf-ocr', key, version ?? sha, '$id/$page'])}',
        jsonEncode({'text': '旧版草稿'})
      ]));

  Future<void> review(int page, String status,
          {bool dirty = false, String? version}) =>
      app.db.writeTxn(() => app.db.db.execute('''
        INSERT OR REPLACE INTO pdf_review_pages
          (book_key,file_sha256,page,revision,source,data_json,dirty,status)
        VALUES(?,?,?,'review','ocr','{}',?,?)
      ''', [key, version ?? sha, page, dirty ? 1 : 0, status]));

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
    expect(
        await manifest(), {'revision': '', 'pages': [], 'protectedPages': []});
    expect((await plan('', job(), version: 'next')).statusCode, 409);
    expect(
        (await http.get(api('$pdf/corrections?sha=next'), headers: b))
            .statusCode,
        409);
    for (final invalid in [
      {...job(), 'engine': 'local'},
      {...job(), 'batch': 1},
      {...job(), 'area': null},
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

  test('OCR updates the text revision only for changed page data', () async {
    final planned = await start([1, 2, 3]);
    expect(planned, store.state());
    expect(planned['preferOcr'], isNull);
    expect(planned['textRevision'], isNull);
    final empty = await finish(1, ' \t\n　');
    expect(empty['lines'], isEmpty);
    final work = empty['work'] as Map;
    expect(work, store.state());
    expect(work['preferOcr'], isNull);
    expect(work['job']['preferOcr'], isNull);
    expect(work['textRevision'], isNotEmpty);
    expect((await manifest())['pages'].single['empty'], true);
    final result = await finish(2, '第一份有效文字');
    final active = result['work'] as Map;
    expect(active, store.state());
    expect(active['preferOcr'], isNull);
    expect(active['job']['preferOcr'], isNull);
    expect(active['textRevision'], isNot(work['textRevision']));
    expect((await manifest())['preferOcr'], isNull);
    final done = (await finish(3, '另一页'))['work'] as Map;
    expect(done['job'], isNull);
    expect(done['preferOcr'], isNull);
    expect(done['textRevision'], isNot(active['textRevision']));
    final rev = done['textRevision'];
    expect((await start([2]))['textRevision'], rev);
    expect((await finish(2, '第一份有效文字'))['work']['textRevision'], rev);
    expect((await clearPage(9))['textRevision'], rev);
    final cleared = await clearPage(2);
    expect(cleared['textRevision'], isNot(rev));
    expect(cleared, store.state());
    await start([2]);
    final cancelled =
        await app.db.writeTxn(() => store.plan(currentRevision(), null));
    expect(cancelled['preferOcr'], isNull);
    expect(cancelled['textRevision'], cleared['textRevision']);
  });

  test(
      'range, resumed and blank pages skip in batches but single pages can be retried',
      () async {
    await start([1, 2]);
    await finish(1, '旧的有效正文');
    await finish(2, '');
    final before = await manifest();
    for (final fields in [(1, true), (2, false)]) {
      for (final page in [1, 2]) {
        final next = await start([page], total: fields.$1, batch: fields.$2);
        expect(store.skipPage(page, next['job']), true);
        final skipped = await finish(page, '批量不应覆盖');
        expect(skipped['skipped'], true);
        expect(skipped['work']['job'], isNull);
        expect(skipped['work']['preferOcr'], isNull);
        expect(skipped['work']['textRevision'], before['textRevision']);
      }
    }
    await start([1]);
    final kept = await finish(1, ' \n ');
    expect(kept['kept'], true);
    expect(kept['skipped'], true);
    expect(kept['work']['preferOcr'], isNull);
    expect(kept['work']['textRevision'], before['textRevision']);
    expect((await manifest())['pages'], before['pages']);
    expect(store.read(1)!['lines'], lines('旧的有效正文'));
    final retry = await start([2]);
    expect(store.skipPage(2, retry['job']), false);
    await finish(2, '单独重识空白页');
    final restored = await manifest();
    expect(restored['preferOcr'], isNull);
    expect(restored['pages'].last['empty'], isNull);
    expect(store.read(2)!['lines'], lines('单独重识空白页'));
  });

  test(
      'legacy crops remain readable but regions cannot enter or resume a whole-page job',
      () async {
    const area = [0.0, 0.0, 0.5, 0.5];
    final crop = {
      ...job(),
      'total': 1,
      'pages': [1],
      'area': {'left': 0, 'top': 0, 'right': .5, 'bottom': .5, 'pageNumber': 1}
    };
    expect(() => store.plan('', crop), throwsFormatException);
    final initial = await start([1], batch: true);
    final rev = initial['revision'] as String;
    await app.db.writeTxn(() => app.db.db.execute('''
      INSERT INTO pdf_ocr_pages(book_key,file_sha256,page,revision,partial,data_json)
      VALUES(?,?,1,'crop',1,?)
    ''', [
          key,
          sha,
          jsonEncode({'lines': lines('历史局部'), 'partial': true})
        ]));
    expect((await manifest())['pages'].single['partial'], true);
    expect(store.read(1, revision: 'crop')!['lines'], lines('历史局部'));
    expect(() => store.checkPage(rev, 1, 'mineru', 'service', area),
        throwsA(isA<OcrChanged>()));
    expect(() => store.finish(rev, 1, lines('区域'), area),
        throwsA(isA<OcrChanged>()));
    expect(store.state(), initial);
    expect(store.skipPage(1, initial['job']), false);
    expect((await finish(1, ''))['kept'], true);
    expect(store.read(1, revision: 'crop')!['partial'], true);
    // A pre-upgrade area plan cannot accidentally replace a full page.
    await app.db.writeTxn(() => app.db.db.execute(
        'UPDATE pdf_ocr_work SET job_json=? WHERE book_key=?',
        [jsonEncode(crop), key]));
    final old = currentRevision();
    for (final box in [null, area]) {
      expect(() => store.checkPage(old, 1, 'mineru', 'service', box),
          throwsA(isA<OcrChanged>()));
      expect(() => store.finish(old, 1, lines('区域'), box),
          throwsA(isA<OcrChanged>()));
    }
    expect(store.read(1)!['lines'], lines('历史局部'));
    await start([1], batch: true);
    await finish(1, '完整替代');
    expect(store.read(1), {'lines': lines('完整替代')});
    expect((await manifest())['pages'].single['partial'], isNull);
  });

  test(
      'confirmed native and empty pages survive late batches and only changed text invalidates confirmation',
      () async {
    final work = PdfReview(store);
    Future<Map> mark(int page, String source, {bool empty = false}) =>
        app.db.writeTxn(() => work.batch(
            empty ? 'confirmEmpty' : 'confirm',
            [
              {'page': page, 'source': source, 'revision': ''}
            ],
            'reviewer'));
    final plan = await start([1, 2]);
    expect(store.skipPage(1, plan['job']), false);
    expect((await mark(1, 'native'))['pages'], [1]);
    expect((await mark(2, 'native', empty: true))['pages'], [2]);
    expect((await manifest())['confirmedPages'], [1, 2]);
    expect((await manifest())['protectedPages'], isEmpty);
    expect(store.skipPage(1, plan['job']), true);
    expect((await finish(1, '迟到结果'))['skipped'], true);
    expect((await finish(2, '覆盖无正文页'))['skipped'], true);
    expect(store.read(1), isNull);
    expect(store.read(2), isNull);
    await start([2], batch: true);
    expect((await finish(2, '指定页码也是批量'))['skipped'], true);
    await start([2]);
    await finish(2, '');
    expect(store.confirmedPages(), {1, 2});
    await start([2]);
    await finish(2, '序');
    expect(store.confirmedPages(), {1});
    expect(work.read(2), isNull);
    expect((await mark(2, 'ocr:stale'))['conflicts'], [2]);
    expect((await mark(2, 'ocr:${currentRevision()}'))['pages'], [2]);
    final revision = store.state()['textRevision'];
    await start([2]);
    await app.db.writeTxn(() => store.finish(
        currentRevision(),
        2,
        [
          {
            'text': '序',
            'box': [0.1, 0.2, 0.6, 0.8]
          }
        ],
        null));
    expect(store.confirmedPages(), {1, 2});
    expect(store.state()['textRevision'], revision);
    expect(work.read(2)!['source'], 'ocr:${currentRevision()}');
    await start([2]);
    await finish(2, '序言');
    expect(store.confirmedPages(), {1});
    expect(work.read(2), isNull);
    expect((await mark(2, 'ocr:${currentRevision()}'))['pages'], [2]);
    await clearPage(2);
    expect(store.confirmedPages(), {1});
    await legacyDraft(1);
    expect(store.confirmedPages(), isEmpty);
    expect(work.pages().single['confirmation'], isNull);
  });

  test(
      'clean proof decisions follow identical OCR but not a changed or removed source',
      () async {
    Future<void> checked(int page) =>
        app.db.writeTxn(() => app.db.db.execute('''
      INSERT INTO pdf_review_pages (book_key,file_sha256,page,revision,source,data_json,dirty,status)
      VALUES(?,?,?,'checked',?,'{}',0,'checked')
    ''', [key, sha, page, 'ocr:${currentRevision()}']));
    List<Map> decisions() =>
        app.db.db.select('SELECT source FROM pdf_review_pages');
    await start([1]);
    await finish(1, '旧文字');
    await checked(1);
    await start([1]);
    await finish(1, '旧文字');
    expect(decisions().single['source'], 'ocr:${currentRevision()}');
    await start([1]);
    await finish(1, '不同文字');
    expect(decisions(), isEmpty);
    await checked(1);
    await clearPage(1);
    expect(decisions(), isEmpty);
  });

  test(
      'old drafts and active reviews protect the exact edition even after a page was sent',
      () async {
    await start([1, 2, 3]);
    for (final page in [1, 2, 3]) {
      await finish(page, '第$page页');
    }
    await legacyDraft(1, version: 'other');
    await review(3, 'pending', version: 'another-edition');
    await review(3, 'done');
    expect((await manifest())['protectedPages'], isEmpty);
    final plan = await start([1]);
    final sent =
        store.checkPage(plan['revision'], 1, 'mineru', 'service', null);
    expect(store.skipPage(1, sent), false);
    await legacyDraft(1);
    expect(store.skipPage(1, sent), true);
    final late = await finish(1, '迟到的结果');
    expect(late['skipped'], true);
    expect(late['work']['textRevision'], plan['textRevision']);
    expect(late['work']['preferOcr'], isNull);
    await review(2, 'checking');
    await review(3, 'pending');
    expect((await manifest())['protectedPages'], [1, 2, 3]);
    final original = store.state();
    for (final page in [null, 1, 2, 3]) {
      await expectLater(clearPage(page), throwsA(isA<OcrDraftProtected>()));
      expect(store.state(), original);
    }
    for (final page in [1, 2, 3]) {
      expect(store.skipPage(page, sent), true);
      expect(store.read(page)!['lines'], lines('第$page页'));
    }
    await review(2, 'draft', dirty: true);
    await review(3, 'done');
    expect((await manifest())['protectedPages'], [1, 2]);
    await expectLater(clearPage(2), throwsA(isA<OcrDraftProtected>()));
    await clearPage(3);
    expect(store.read(3), isNull);
    expect(store.read(2), isNotNull);
    expect(store.read(1), isNotNull);
  });

  test(
      'saved, conflicting and partial corrections prevent reruns but survive clearing machine pages',
      () async {
    await start([1, 2, 3]);
    for (final page in [1, 2, 3]) {
      await finish(page, '机器$page');
    }
    await app.db.writeTxn(() {
      void save(int page, String writer, {bool partial = false}) {
        final correction = ThoughtVersions.initial(
            app.db.nextServerHlc(nodeId: writer),
            jsonEncode(
                {if (partial) 'partial': true, 'lines': lines('人工$writer')}));
        app.db.putReadingDataRecordsInTxn(
            kind: 'corrections',
            incomingRecords: {'$id/$page': correction.toJson()},
            sourceDevice: writer);
      }

      save(1, 'editor');
      save(2, 'first');
      save(2, 'second');
      save(3, 'crop', partial: true);
    });
    final protected = await manifest();
    expect(protected['protectedPages'], [1, 2, 3]);
    for (final page in [1, 2, 3]) {
      expect(store.corrected(page), true);
      final next = await start([page]);
      expect(store.skipPage(page, next['job']), true);
      expect((await finish(page, '迟到'))['skipped'], true);
    }
    await clearPage(null);
    final after = await manifest();
    expect(after['pages'], isEmpty);
    expect(after['protectedPages'], [1, 2, 3]);
    final edits = jsonDecode(
        (await http.get(api('$pdf/corrections?sha=$sha'), headers: a)).body);
    expect(edits['items'], hasLength(3));
    expect(edits['items'][1]['hasConflict'], true);
    expect(edits['items'][2]['data']['partial'], true);
  });

  test(
      'legacy whitespace-only pages are empty but a blank first line is not enough',
      () async {
    await start([1, 2]);
    await app.db.writeTxn(() {
      for (final page in [1, 2]) {
        app.db.db.execute('''
          INSERT INTO pdf_ocr_pages(book_key,file_sha256,page,revision,partial,data_json)
          VALUES(?,?,?,'legacy',0,?)
        ''', [
          key,
          sha,
          page,
          jsonEncode({
            'lines': [...lines(' \n\t　'), if (page == 2) ...lines('有效正文')]
          })
        ]);
      }
    });
    final pages = (await manifest())['pages'] as List;
    expect(pages.first['empty'], true);
    expect(pages.last['empty'], isNull);
    expect(jsonEncode(pages), isNot(contains('有效正文')));
  });

  test(
      'obsolete source switches are rejected without changing work and protected clears are atomic',
      () async {
    await start([1, 2]);
    await finish(1, '第一页');
    await finish(2, '第二页');
    final before = currentRevision();
    expect((await setPreference(before, 'true')).statusCode, 400);
    expect((await setPreference(before, true, extra: {'job': null})).statusCode,
        400);
    expect((await setPreference(before, true, extra: {'page': 1})).statusCode,
        400);
    expect(currentRevision(), before);
    expect((await setPreference(before, true)).statusCode, 400);
    expect((await setPreference(before, false)).statusCode, 400);
    expect(currentRevision(), before);
    expect(store.state().containsKey('preferOcr'), false);
    expect((await manifest())['pages'], hasLength(2));
    await review(2, 'pending');
    final protected = await manifest();
    for (final page in [2, null]) {
      final response = await http.delete(api('$pdf/recognition?sha=$sha'),
          headers: a,
          body: jsonEncode({
            'revision': currentRevision(),
            'confirm': true,
            if (page != null) 'page': page,
          }));
      expect(response.statusCode, 409);
      expect(jsonDecode(response.body)['error'], 'protected_review');
      expect(await manifest(), protected);
    }
  });

  Future<void> idle() async {
    for (var i = 0; i < 500 && app.fts.getStatus()['indexing'] == true; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(app.fts.getStatus()['indexing'], false);
    expect(app.fts.getStatus()['indexError'], false);
  }

  Future<String> mockProvider(Future<void> Function() onRequest) async {
    final remote = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => remote.close(force: true));
    remote.listen((req) async {
      await req.drain<void>();
      await onRequest();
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
    return provider['scope'] as String;
  }

  Future<http.Response> runPage(String scope, int page, String rev) =>
      http.post(api('$pdf/ocr/$page'),
          headers: b,
          body: jsonEncode({
            'sha': sha,
            'scope': scope,
            'engine': 'mineru',
            'revision': rev
          }));

  var canRender = false, canRead = false;
  try {
    canRender = Process.runSync('pdftoppm', ['-v']).exitCode == 0;
    canRead = Process.runSync('pdftotext', ['-v']).exitCode == 0;
  } on ProcessException {/* optional on CI */}

  test('clearing OCR does not extract native text until an explicit build',
      () async {
    List<int> pages(String q) => app.fts
        .search(query: q, scope: 'passages', bookKey: key)
        .map((h) => h.sectionIndex + 1)
        .toList()
      ..sort();
    await start([1, 2]);
    await finish(1, '合成机器结果第一页');
    await finish(2, '合成机器结果第二页');
    await app.fts.indexBookIfNeeded(key);
    expect(pages('合成机器结果'), [1, 2]);
    expect(pages('中文检索'), isEmpty);
    final clear = await http.delete(api('$pdf/recognition?sha=$sha'),
        headers: a,
        body: jsonEncode({'revision': currentRevision(), 'confirm': true}));
    expect(clear.statusCode, 200);
    await idle();
    expect(pages('合成机器结果'), isEmpty);
    expect(pages('中文检索'), isEmpty);
    expect(app.fts.bookStatuses()[key], 'stale');
    await app.fts.indexBookIfNeeded(key);
    expect(pages('中文检索'), [2]);
    expect(app.fts.semantics.running, false);
  }, skip: canRead ? false : 'Requires pdftotext');

  test(
      'OCR pause and completion leave the existing index stale until an explicit build',
      () async {
    var calls = 0;
    final scope = await mockProvider(() async {
      calls++;
    });
    await app.fts.indexBookIfNeeded(key);
    app.db.db.execute('''
      CREATE TEMP TABLE refreshed(book TEXT);
      CREATE TEMP TRIGGER count_refresh AFTER INSERT ON fts_book_status
      BEGIN INSERT INTO refreshed VALUES(NEW.book_key); END;
    ''');
    int publications() => app.db.db.select('SELECT * FROM refreshed').length;
    final planned = await plan('', {
      ...job(scope),
      'pages': [1, 2, 3],
      'total': 3,
      'preferOcr': true,
    });
    expect(planned.statusCode, 200);
    expect(jsonEncode(await manifest()), isNot(contains('preferOcr')));
    for (final page in [1, 2]) {
      final result = await runPage(scope, page, currentRevision());
      expect(result.statusCode, 200, reason: result.body);
    }
    expect(publications(), 0);
    expect(store.state()['job']['pages'], [3]);
    // Wait beyond the former three-second disconnect timer.
    await Future<void>.delayed(const Duration(milliseconds: 3700));
    await idle();
    expect(publications(), 0);
    expect(app.fts.bookStatuses()[key], 'stale');
    expect(app.fts.search(query: '合成结果', scope: 'passages', bookKey: key),
        isEmpty);
    final last = await runPage(scope, 3, currentRevision());
    expect(last.statusCode, 200, reason: last.body);
    await idle();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(publications(), 0);
    expect(await app.fts.searchBook(key, '合成结果'), isEmpty);
    expect(publications(), 0);
    await app.fts.indexBookIfNeeded(key);
    expect(publications(), 1);
    expect(app.fts.search(query: '合成结果', scope: 'passages', bookKey: key),
        hasLength(3));
    expect(store.state()['job'], isNull);
    expect(calls, 3);
  }, skip: canRead && canRender ? false : 'Requires Poppler');

  test(
      'confirmed OCR commits before the response, lost reply never resends a paid page',
      () async {
    var calls = 0;
    final scope = await mockProvider(() async {
      calls++;
    });
    final start = await plan('', job(scope));
    final revision = jsonDecode(start.body)['revision'];
    expect(calls, 0);
    expect((await runPage(scope, 3, revision)).statusCode, 409);
    expect(calls, 0);
    Future<http.Response> crop({String? workRevision}) =>
        http.post(api('$pdf/ocr/1'),
            headers: b,
            body: jsonEncode({
              'sha': sha,
              'engine': 'mineru',
              'scope': scope,
              if (workRevision != null) 'revision': workRevision,
              'area': [0, 0, .5, .5],
            }));
    final forbidden = await crop(workRevision: revision);
    expect(forbidden.statusCode, anyOf(400, 409));
    expect(currentRevision(), revision);
    expect(calls, 0);
    final first = await runPage(scope, 1, revision);
    expect(first.statusCode, 200, reason: first.body);
    expect(calls, 1);
    final resumed = await manifest();
    expect(resumed['job']['pages'], [2]);
    expect((await runPage(scope, 1, revision)).statusCode, 409);
    expect((await runPage(scope, 1, resumed['revision'])).statusCode, 409);
    expect(calls, 1);
    final second = await runPage(scope, 2, resumed['revision']);
    expect(second.statusCode, 200, reason: second.body);
    final done = await manifest();
    expect(done['job'], isNull);
    expect(done['pages'], hasLength(2));
    expect(calls, 2);
    // A one-page range is still a batch. A draft on another page is
    // protected even if it appeared after the user confirmed the job.
    for (final page in [1, 3]) {
      final next = await plan(currentRevision(), {
        ...job(scope),
        'pages': [page],
        'total': 1,
        'batch': page == 1,
        'preferOcr': true,
      });
      expect(next.statusCode, 200);
      if (page == 3) await legacyDraft(page);
      final skipped =
          await runPage(scope, page, jsonDecode(next.body)['revision']);
      expect(skipped.statusCode, 200, reason: skipped.body);
      expect(jsonDecode(skipped.body)['skipped'], true);
      expect(calls, 2);
      expect(store.state()['textRevision'], done['textRevision']);
      expect(store.state()['preferOcr'], isNull);
    }
    final before = await manifest();
    final extraction = await crop();
    expect(extraction.statusCode, 200, reason: extraction.body);
    expect(jsonDecode(extraction.body)['lines'].single['text'], '合成结果');
    expect(calls, 3);
    expect(await manifest(), before);
  }, skip: canRender ? false : 'Requires pdftoppm');
}
