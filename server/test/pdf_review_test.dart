import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/pdf_corrections.dart';
import 'package:anx_cloud_server/storage/pdf_ocr_engines.dart';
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
  late HttpServer model;
  late String sha, pdf, scope;
  late Map<String, String> headers;
  var modelAnswer = '';
  var calls = 0;
  String? finishReason;
  Completer<void>? modelEntered, modelRelease;

  Uri api(String path) =>
      Uri.parse('http://127.0.0.1:${listener.port}/api/$path');
  String reviewEndpoint(int page) => '$pdf/review/$page?sha=$sha';

  Future<http.Response> runProof(int page, String base,
          {String source = 'native',
          String revision = '',
          bool single = false}) =>
      http.post(api('$pdf/ocr/$page'),
          headers: headers,
          body: jsonEncode({
            'engine': 'vision',
            'scope': scope,
            'sha': sha,
            'proofPage': {
              'source': source,
              'revision': revision,
              'base': base,
              'single': single,
            }
          }));

  Map reviewItem(List items, int page) =>
      items.cast<Map>().singleWhere((item) => item['page'] == page);

  Future<Map> allReviews() async => jsonDecode(
      (await http.get(api('$pdf/review?sha=$sha'), headers: headers)).body);

  Map modelResponse(int count, List<Map<String, Object?>> changes,
          {bool uncertain = false}) =>
      {
        'lineCount': count,
        'suspectedOmissionOrMisalignment': uncertain,
        'changes': changes,
      };

  String editToken(int page) {
    final id = PdfCorrections.bookId(
        app.db.getBook(Uri.decodeComponent(pdf.substring(4)))!.record.fileMd5!);
    final row = app.db.db.select(
        "SELECT payload_json FROM reading_data_items WHERE kind='corrections' AND item_key=?",
        ['$id/$page']).single;
    return 'edit:${PdfCorrections.version(ThoughtVersions.fromJson(jsonDecode(row['payload_json'] as String) as Map))}';
  }

  Future<void> putCorrection(int page, String text, String node) async {
    final key = Uri.decodeComponent(pdf.substring(4));
    final id = PdfCorrections.bookId(app.db.getBook(key)!.record.fileMd5!);
    final lines = text.split('\n');
    final data = {
      'lines': [
        for (final line in lines)
          {
            'text': line,
            'box': [0.0, 0.0, 1.0, 1.0]
          }
      ]
    };
    await app.db.writeTxn(() {
      final stamp = app.db.nextServerHlc(nodeId: node);
      app.db.putReadingDataRecordsInTxn(
          kind: 'corrections',
          incomingRecords: {
            '$id/$page':
                ThoughtVersions.initial(stamp, jsonEncode(data)).toJson()
          },
          sourceDevice: node);
    });
  }

  Future<http.Response> pageDraft(int page, Map body) => http
      .put(api(reviewEndpoint(page)), headers: headers, body: jsonEncode(body));

  Future<http.Response> batch(String action, List<Map> pages) =>
      http.post(api('$pdf/review?sha=$sha'),
          headers: headers,
          body: jsonEncode({'action': action, 'pages': pages}));

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('reader_pdf_review_');
    app = AnxCloudApp(dataDir: dir.path);
    listener = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    model = await HttpServer.bind('127.0.0.1', 0);
    calls = 0;
    finishReason = null;
    modelAnswer = jsonEncode(modelResponse(1, []));
    modelEntered = null;
    modelRelease = null;
    model.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      calls++;
      if (modelEntered != null && !modelEntered!.isCompleted) {
        modelEntered!.complete();
      }
      if (modelRelease != null) await modelRelease!.future;
      expect(body, contains('data:image/png;base64,'));
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'choices': [
          {
            if (finishReason != null) 'finish_reason': finishReason,
            'message': {'content': modelAnswer}
          }
        ]
      }));
      await request.response.close();
    });
    final bytes = pdfFixture();
    final md5sum = md5.convert(bytes).toString();
    sha = sha256.convert(bytes).toString();
    pdf = 'pdf/${Uri.encodeComponent('md5:$md5sum')}';
    final device = await app.auth
        .issueDeviceToken(deviceName: 'pdf-review-test', platform: 'web');
    headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
    final imported = await http.post(api('books/import'),
        headers: {...headers, 'x-filename': 'review.pdf'}, body: bytes);
    expect(imported.statusCode, 201, reason: imported.body);
    final configured = await http.put(api('services/config'),
        headers: headers,
        body: jsonEncode({
          'ai': {
            'providers': [
              {
                'id': 'fixture',
                'model': 'proof-fixture',
                'baseUrl': 'http://127.0.0.1:${model.port}/v1',
                'apiKey': 'synthetic-only'
              }
            ],
            'routes': {
              'ocr': {'id': 'fixture', 'model': 'proof-fixture'}
            }
          }
        }));
    expect(configured.statusCode, 200, reason: configured.body);
    scope = PdfOcrEngine.read(app.servicesConfig, 'vision')!.scope;
  });

  tearDown(() async {
    await model.close(force: true);
    await listener.close(force: true);
    await app.close();
    await dir.delete(recursive: true);
  });

  test(
      'a draft can refer to an exact correction revision without transmitting the base again',
      () async {
    await putCorrection(2, '原文', 'author');
    final source = editToken(2);
    final draft = await pageDraft(2, {
      'source': source,
      'revision': '',
      'text': '校正',
      'choices': {},
    });
    expect(draft.statusCode, 200);
    final row = jsonDecode(draft.body);
    expect(row['base'], '原文');
    await putCorrection(2, '他端修改', 'other');
    expect(
        (await pageDraft(2, {
          'source': source,
          'revision': row['revision'],
          'text': '新修改',
          'choices': {},
        }))
            .statusCode,
        409);
  });

  test(
      'rejects invalid physical pages in plans, thumbnails, drafts and decisions',
      () async {
    final invalid = await http.put(api('$pdf/recognition?sha=$sha'),
        headers: headers,
        body: jsonEncode({
          'revision': '',
          'job': {
            'engine': 'vision',
            'scope': scope,
            'pages': [1, 4],
            'total': 2
          },
        }));
    expect(invalid.statusCode, 422);
    expect(jsonDecode(invalid.body)['message'], contains('3 页'));
    expect(
        (await http.get(api('$pdf/thumbnail/4294967297?sha=$sha'),
                headers: headers))
            .statusCode,
        422);
    expect(
        (await pageDraft(4, {
          'source': 'native',
          'revision': '',
          'base': 'a',
          'text': 'b',
          'choices': {}
        }))
            .statusCode,
        422);
    expect(
        (await batch('confirm', [
          {'page': 4, 'source': 'native', 'revision': ''}
        ]))
            .statusCode,
        422);
    expect((await allReviews())['items'], isEmpty);
    expect(calls, 0);
  });

  test('a failed reproof retains prior human decisions about suggested lines',
      () async {
    modelAnswer = jsonEncode(modelResponse(1, [
      {'line': 1, 'before': '序', 'after': '序言'},
    ]));
    final proposal = jsonDecode((await runProof(2, '序')).body);
    final rejected = jsonDecode((await pageDraft(2, {
      ...proposal,
      'text': '序',
      'choices': {'0': 'reject'},
    }))
        .body);
    modelAnswer = jsonEncode(modelResponse(1, [], uncertain: true));
    final retry =
        await runProof(2, '序', revision: rejected['revision'], single: true);
    expect(retry.statusCode, 422);
    final failed = reviewItem((await allReviews())['items'], 2);
    expect(failed['status'], 'failed');
    expect(failed['changes'], rejected['changes']);
    expect(failed['text'], '序');
  });

  test('a long manual correction keeps the entire draft and saved text',
      () async {
    final text = 'x' * ((1 << 20) + 1);
    final draft = await pageDraft(1, {
      'source': 'native',
      'revision': '',
      'base': text,
      'text': text + 'end',
      'choices': {},
    });
    expect(draft.statusCode, 200);
    final row = jsonDecode(draft.body);
    expect(row['text'], text + 'end');
    final saved = await batch('save', [
      {'page': 1, 'revision': row['revision'], 'source': 'native'}
    ]);
    expect(jsonDecode(saved.body)['pages'], [1]);
    final records = jsonDecode(
        (await http.get(api('$pdf/corrections?sha=$sha'), headers: headers))
            .body);
    expect(jsonEncode(records['items']), contains(text + 'end'));
  });

  test('out-of-range physical page never reaches an external service',
      () async {
    final invalid = await runProof(4294967297, 'page');
    expect(invalid.statusCode, 422);
    expect(calls, 0);
    expect((await allReviews())['items'], isEmpty);
  });

  test('only an online owner can dispatch a waiting page, once and in order',
      () async {
    modelEntered = Completer<void>();
    modelRelease = Completer<void>();
    final second =
        await app.auth.issueDeviceToken(deviceName: 'other', platform: 'web');
    final other = {...headers, 'authorization': 'Bearer ${second.token}'};
    Future<http.Response> submit(int page,
            {String? ticket, String text = 'next'}) =>
        http.post(api('$pdf/ocr/$page'),
            headers: other,
            body: jsonEncode({
              'sha': sha,
              'engine': 'vision',
              'scope': scope,
              'queue': true,
              if (ticket != null) 'ticket': ticket,
              'proofPage': {
                'source': 'native',
                'revision': '',
                'base': text,
                'single': true
              },
            }));
    final first = runProof(1, 'first');
    try {
      await modelEntered!.future.timeout(const Duration(seconds: 5));
      final next = await submit(2), later = await submit(3);
      expect(next.statusCode, 202);
      expect(later.statusCode, 202);
      final a = jsonDecode(next.body)['queue'];
      final b = jsonDecode(later.body)['queue'];
      expect(a['ahead'], 1);
      expect(b['ahead'], 2);
      final id = a['ticket'] as String, last = b['ticket'] as String;
      final position = api('pdf/ocr-queue/$id');
      final end = api('pdf/ocr-queue/$last');
      expect((await http.get(position, headers: headers)).statusCode, 409);
      expect((await http.delete(position, headers: headers)).statusCode, 409);
      expect((await submit(3, ticket: last)).statusCode, 202);
      expect((await http.delete(position, headers: other)).statusCode, 200);
      expect((await submit(2, ticket: id)).statusCode, 409);
      expect(
          jsonDecode((await http.get(end, headers: other)).body)['queue']
              ['ahead'],
          1);
      expect((await allReviews())['items'], hasLength(1));
      modelRelease!.complete();
      expect((await first).statusCode, 200);
      expect(
          jsonDecode((await http.get(end, headers: other)).body)['queue']
              ['ahead'],
          0);
      expect(
          (await submit(3, ticket: last, text: 'different')).statusCode, 409);
      expect((await submit(2, ticket: last)).statusCode, 409);
      expect(calls, 1);
      final result = await submit(3, ticket: last);
      expect(result.statusCode, 200, reason: result.body);
      expect((await submit(3, ticket: last)).statusCode, 409);
      expect((await http.get(end, headers: other)).statusCode, 409);
      expect(calls, 2);
    } finally {
      if (!modelRelease!.isCompleted) modelRelease!.complete();
      await first;
    }
  });

  test('a valid-looking answer cut short by the provider needs explicit retry',
      () async {
    finishReason = 'length';
    final first = await runProof(1, 'core');
    expect(first.statusCode, 422, reason: first.body);
    expect(jsonDecode(first.body)['error'], 'model_length');
    final failed = reviewItem((await allReviews())['items'], 1);
    expect(failed['status'], 'failed');
    finishReason = 'stop';
    expect((await runProof(1, 'core', revision: failed['revision'])).statusCode,
        409);
    expect(calls, 1);
    final retry =
        await runProof(1, 'core', revision: failed['revision'], single: true);
    expect(retry.statusCode, 200, reason: retry.body);
    expect(calls, 2);
  });

  test('dense native proof maps the last changed line past blank rows',
      () async {
    final lines = [...List.filled(2001, 'x'), '', 'tail'];
    modelAnswer = jsonEncode(modelResponse(2002, [
      {'line': 2002, 'before': 'tail', 'after': 'last'},
    ]));
    final result = await runProof(1, lines.join('\n'));
    expect(result.statusCode, 200, reason: result.body);
    final row = jsonDecode(result.body);
    expect(row['changes'].single['line'], 2002);
    expect(row['base'], lines.join('\n'));
  });

  test(
      'human confirmations survive reopening without writing or reindexing text',
      () async {
    final key = Uri.decodeComponent(pdf.substring(4));
    final second =
        await app.auth.issueDeviceToken(deviceName: 'other', platform: 'web');
    final other = {...headers, 'authorization': 'Bearer ${second.token}'};
    await app.fts.indexBookIfNeeded(key);
    final indexed = app.db.db
        .select('SELECT * FROM fts_current WHERE book_key=?', [key]).single;
    final dirty = app.db.db.select('SELECT * FROM fts_dirty WHERE id=?', [key]);
    final seq = app.db.latestSeq;
    Map native(int page) => {'page': page, 'source': 'native', 'revision': ''};
    expect(jsonDecode((await batch('confirm', [native(1)])).body), {
      'pages': [1],
      'conflicts': [],
    });
    expect(jsonDecode((await batch('confirmEmpty', [native(3)])).body)['pages'],
        [3]);
    expect((await batch('confirm', [native(1), native(3)])).statusCode, 400);
    final reopened = jsonDecode(
        (await http.get(api('$pdf/review?sha=$sha'), headers: other)).body);
    final confirmed = reviewItem(reopened['items'], 1);
    final empty = reviewItem(reopened['items'], 3);
    expect(confirmed['confirmation'], 'correct');
    expect(empty['confirmation'], 'empty');
    for (final item in [confirmed, empty]) {
      expect(
          item.keys,
          unorderedEquals([
            'page',
            'source',
            'revision',
            'status',
            'dirty',
            'confirmation'
          ]));
      expect(item['dirty'], false);
    }
    expect(PdfReview.confirmedPages(app.db, key, sha), {1, 3});
    expect(PdfReview.confirmedPages(app.db, key, 'different'), isEmpty);
    expect((await batch('unconfirm', [confirmed, empty])).statusCode, 400);
    expect(
        jsonDecode((await batch('unconfirm', [native(1)])).body)['conflicts'],
        [1]);
    expect(
        jsonDecode((await batch('unconfirm', [confirmed])).body)['pages'], [1]);
    expect(PdfReview.confirmedPages(app.db, key, sha), {3});
    expect((await allReviews())['items'], [empty]);
    expect(jsonDecode((await batch('unconfirm', [empty])).body)['pages'], [3]);
    expect(PdfReview.confirmedPages(app.db, key, sha), isEmpty);
    expect(app.db.latestSeq, seq);
    expect(
        app.db.db.select(
            "SELECT * FROM reading_data_items WHERE kind='corrections'"),
        isEmpty);
    expect(app.db.db.select('SELECT * FROM pdf_ocr_work'), isEmpty);
    expect(
        app.db.db
            .select('SELECT * FROM fts_current WHERE book_key=?', [key]).single,
        indexed);
    expect(
        app.db.db.select('SELECT * FROM fts_dirty WHERE id=?', [key]), dirty);
    expect(calls, 0);

    // Recording a missing character is still a real, separate correction.
    final draft = jsonDecode((await pageDraft(3, {
      ...native(3),
      'base': '',
      'text': '一',
      'choices': {},
    }))
        .body);
    expect(jsonDecode((await batch('save', [draft])).body)['pages'], [3]);
    final source = editToken(3);
    final ref = {...native(3), 'source': source};
    expect(jsonDecode((await batch('confirmEmpty', [ref])).body)['conflicts'],
        [3]);
    expect(jsonDecode((await batch('confirm', [ref])).body)['pages'], [3]);
    expect(PdfReview.confirmedPages(app.db, key, sha), {3});
    final row = reviewItem((await allReviews())['items'], 3);
    expect(jsonDecode((await batch('unconfirm', [row])).body)['pages'], [3]);
    expect(editToken(3), source);
    final edits = jsonDecode(
        (await http.get(api('$pdf/corrections?sha=$sha'), headers: other))
            .body);
    expect(edits['items'].single['data']['lines'].single['text'], '一');
    expect(calls, 0);
  });

  test(
      'only current clean AI checks can be confirmed in a batch and undone separately',
      () async {
    final key = Uri.decodeComponent(pdf.substring(4));
    final refs = <Map>[];
    for (var page = 1; page <= 3; page++) {
      refs.add(jsonDecode((await runProof(page, '第$page章')).body));
    }
    expect(PdfReview.confirmedPages(app.db, key, sha), isEmpty);
    expect(
        jsonDecode(
            (await batch('confirmEmpty', [refs.first])).body)['conflicts'],
        [1]);
    final wrongSource = {...refs.first, 'source': 'ocr:other'};
    expect(
        jsonDecode(
            (await batch('confirmChecked', [wrongSource])).body)['conflicts'],
        [1]);
    final dirty = jsonDecode((await pageDraft(3, {
      ...refs.last,
      'base': '第3章',
      'text': '第三章',
      'choices': {},
    }))
        .body);
    expect(dirty['dirty'], true);
    final result = jsonDecode((await batch('confirmChecked', refs)).body);
    expect(result, {
      'pages': [1, 2],
      'conflicts': [3]
    });
    expect(PdfReview.confirmedPages(app.db, key, sha), {1, 2});
    final snapshot = (await allReviews())['items'] as List;
    final first = reviewItem(snapshot, 1);
    final next = reviewItem(snapshot, 2);
    expect(first['status'], 'checked');
    expect(first['confirmation'], 'correct');
    expect(first['base'], isNull);
    expect(reviewItem(snapshot, 3), dirty);
    expect(
        jsonDecode(
            (await batch('confirmChecked', [first, dirty])).body)['conflicts'],
        [1, 3]);
    expect((await runProof(1, '第1章', revision: first['revision'])).statusCode,
        409);
    expect(calls, 3);
    expect(jsonDecode((await batch('unconfirm', [first])).body)['pages'], [1]);
    final undone = reviewItem((await allReviews())['items'], 1);
    expect(undone['status'], 'checked');
    expect(undone['confirmation'], isNull);
    expect(PdfReview.confirmedPages(app.db, key, sha), {2});
    expect(reviewItem((await allReviews())['items'], 2), next);
    await putCorrection(1, '新校正', 'other');
    await putCorrection(1, '另一版本', 'third');
    expect(
        jsonDecode((await batch('confirmChecked', [undone])).body)['conflicts'],
        [1]);
    await putCorrection(2, '更新', 'other');
    expect(PdfReview.confirmedPages(app.db, key, sha), isEmpty);
    expect(
        reviewItem((await allReviews())['items'], 2)['confirmation'], isNull);
    expect(
        jsonDecode((await batch('unconfirm', [next])).body)['conflicts'], [2]);
    final checkedEdit = jsonDecode((await runProof(2, '更新',
            source: editToken(2), revision: next['revision'], single: true))
        .body);
    expect(checkedEdit['status'], 'checked');
    expect(
        jsonDecode(
            (await batch('confirmChecked', [checkedEdit])).body)['conflicts'],
        [2]);
    expect(calls, 4);
  });

  test(
      'cloud proof resolves an OCR revision directly and refuses a stale one before dispatch',
      () async {
    final key = Uri.decodeComponent(pdf.substring(4));
    await app.db.writeTxn(() => app.db.db.execute('''
      INSERT INTO pdf_ocr_pages(book_key,file_sha256,page,revision,partial,data_json)
      VALUES(?,?,2,'source-v1',0,?)
    ''', [
          key,
          sha,
          jsonEncode({
            'lines': [
              {
                'text': '当前文字',
                'box': [0, 0, 1, 1]
              }
            ]
          })
        ]));
    Future<http.Response> send(String token) => http.post(api('$pdf/ocr/2'),
        headers: headers,
        body: jsonEncode({
          'engine': 'vision',
          'scope': scope,
          'sha': sha,
          'proofPage': {'source': token, 'revision': '', 'single': false}
        }));
    expect((await send('ocr:stale')).statusCode, 409);
    expect((await send('native')).statusCode, 409);
    expect(calls, 0);
    modelAnswer = jsonEncode(modelResponse(1, [
      {'line': 1, 'before': '当前文字', 'after': '校对文字'}
    ]));
    final answer = await send('ocr:source-v1');
    expect(answer.statusCode, 200, reason: answer.body);
    expect(jsonDecode(answer.body)['base'], '当前文字');
    expect(calls, 1);
    expect((await send('ocr:source-v1')).statusCode, 409);
    expect(calls, 1);
  });

  test('single page proof distinguishes suggestions, no changes and failures',
      () async {
    modelAnswer = jsonEncode(modelResponse(2, [
      {'line': 2, 'before': '第二行', 'after': '第2行'}
    ]));
    final changed = await runProof(2, '第一行\n第二行');
    expect(changed.statusCode, 200, reason: changed.body);
    final pending = jsonDecode(changed.body);
    expect(pending['status'], 'pending');
    for (final action in ['confirm', 'confirmChecked']) {
      expect(
          jsonDecode((await batch(action, [pending])).body)['conflicts'], [2]);
    }
    expect(pending['changes'], [
      {'line': 1, 'before': '第二行', 'after': '第2行'}
    ]);
    expect(calls, 1);

    modelAnswer = jsonEncode(modelResponse(1, []));
    final checked = await runProof(3, '没有差异');
    expect(checked.statusCode, 200, reason: checked.body);
    expect(jsonDecode(checked.body)['status'], 'checked');
    expect(jsonDecode(checked.body)['changes'], isNull,
        reason: 'checked pages may omit an empty changes field');
    expect(calls, 2);

    modelAnswer = jsonEncode(modelResponse(1, [], uncertain: true));
    final failed = await runProof(1, '可能错位');
    expect(failed.statusCode, 422, reason: failed.body);
    final failedItem = reviewItem((await allReviews())['items'], 1);
    expect(failedItem['status'], 'failed');
    expect(calls, 3);

    final implicitRetry =
        await runProof(1, '可能错位', revision: failedItem['revision']);
    expect(implicitRetry.statusCode, 409, reason: implicitRetry.body);
    expect(calls, 3,
        reason:
            'failed attempts must not retry without explicit single-page confirmation');
    modelAnswer = jsonEncode(modelResponse(1, []));
    final explicitRetry = await runProof(1, '可能错位',
        revision: failedItem['revision'], single: true);
    expect(explicitRetry.statusCode, 200, reason: explicitRetry.body);
    expect(jsonDecode(explicitRetry.body)['status'], 'checked');
    expect(calls, 4);
  });

  test(
      'rejecting all changes allows a separate human decision without erasing the AI proposal',
      () async {
    modelAnswer = jsonEncode(modelResponse(1, [
      {'line': 1, 'before': '序', 'after': '序言'}
    ]));
    final proposal = jsonDecode((await runProof(2, '序')).body);
    final rejected = jsonDecode((await pageDraft(2, {
      ...proposal,
      'text': '序',
      'choices': {'0': 'reject'},
    }))
        .body);
    expect(rejected['dirty'], false);
    expect(rejected['status'], 'reviewed');
    expect(
        jsonDecode(
            (await batch('confirmChecked', [rejected])).body)['conflicts'],
        [2]);
    expect(jsonDecode((await batch('confirm', [rejected])).body)['pages'], [2]);
    final reviewed = reviewItem((await allReviews())['items'], 2);
    expect(reviewed['confirmation'], 'correct');
    expect(
        (await http.delete(api(reviewEndpoint(2)),
                headers: headers,
                body: jsonEncode(
                    {'revision': reviewed['revision'], 'confirm': true})))
            .statusCode,
        409);
    expect(
        (await pageDraft(2, {
          ...reviewed,
          'text': '序言',
          'choices': {'0': 'accept'},
        }))
            .statusCode,
        409);
    expect(
        jsonDecode((await batch('unconfirm', [reviewed])).body)['pages'], [2]);
    final undone = reviewItem((await allReviews())['items'], 2);
    expect(undone['changes'], rejected['changes']);
    expect(undone['confirmation'], isNull);
    expect(undone['text'], '序');
    expect(calls, 1);
  });

  test(
      'manual edits and rejected suggestions survive batch accept and one save',
      () async {
    modelAnswer = jsonEncode(modelResponse(3, [
      {'line': 1, 'before': '甲', 'after': '模型甲'},
      {'line': 2, 'before': '乙', 'after': '模型乙'},
      {'line': 3, 'before': '丙', 'after': '模型丙'}
    ]));
    final page2 = jsonDecode((await runProof(2, '甲\n乙\n丙')).body);
    expect(page2['status'], 'pending');
    final manual2 = await pageDraft(2, {
      'source': 'native',
      'revision': page2['revision'],
      'base': '甲\n乙\n丙',
      'text': '甲\n手改乙\n丙',
      'choices': {'1': 'manual', '2': 'reject'}
    });
    expect(manual2.statusCode, 200, reason: manual2.body);

    modelAnswer = jsonEncode(modelResponse(2, [
      {'line': 1, 'before': '丁', 'after': '模型丁'},
      {'line': 2, 'before': '戊', 'after': '模型戊'}
    ]));
    final page3 = jsonDecode((await runProof(3, '丁\n戊')).body);
    final manual3 = await pageDraft(3, {
      'source': 'native',
      'revision': page3['revision'],
      'base': '丁\n戊',
      'text': '手改丁\n戊',
      'choices': {'0': 'manual', '1': 'reject'}
    });
    expect(manual3.statusCode, 200, reason: manual3.body);
    expect(jsonDecode(manual3.body)['dirty'], true);

    final beforeAccept = await allReviews();
    final accept = await batch('accept', [
      {'page': 2, 'revision': jsonDecode(manual2.body)['revision']},
      {'page': 3, 'revision': jsonDecode(manual3.body)['revision']}
    ]);
    expect(accept.statusCode, 200, reason: accept.body);
    expect(jsonDecode(accept.body)['pages'], [2]);
    expect(jsonDecode(accept.body)['conflicts'], [3]);
    final afterAccept = await allReviews();
    final accepted2 = reviewItem(afterAccept['items'], 2);
    expect(accepted2['text'], '模型甲\n手改乙\n丙');
    expect(accepted2['changes'][0]['choice'], 'accept');
    expect(accepted2['changes'][1]['choice'], 'manual');
    expect(accepted2['changes'][2]['choice'], 'reject');
    expect(reviewItem(afterAccept['items'], 3)['text'], '手改丁\n戊');
    expect(beforeAccept['items'], hasLength(2));

    final saved = await batch('save', [
      {'page': 2, 'revision': accepted2['revision']},
      {'page': 3, 'revision': reviewItem(afterAccept['items'], 3)['revision']}
    ]);
    expect(saved.statusCode, 200, reason: saved.body);
    expect(jsonDecode(saved.body)['pages'], [2, 3]);
    expect(jsonDecode(saved.body)['conflicts'], isEmpty);
    expect(jsonDecode(saved.body)['seq'], isA<int>());
    final corrections = jsonDecode(
        (await http.get(api('$pdf/corrections?sha=$sha'), headers: headers))
            .body);
    final texts = {
      for (final row in corrections['items'])
        int.parse(row['id'].toString().split('/').last):
            (row['data']['lines'] as List)
                .map((line) => line['text'])
                .join('\n')
    };
    expect(texts, {2: '模型甲\n手改乙\n丙', 3: '手改丁\n戊'});
    expect((await allReviews())['items'], isEmpty,
        reason: 'fully decided pages leave the review register after one save');
  });

  test('reproof of a saved correction is explicit and undo removes only it',
      () async {
    await putCorrection(2, '已校正行', 'seed-correction');
    final source = editToken(2);
    modelAnswer = jsonEncode(modelResponse(1, []));
    final blocked = await runProof(2, '已校正行', source: source);
    expect(blocked.statusCode, 409,
        reason: 'a confirmed correction is protected from batch reproof');
    expect(calls, 0);
    final checked = await runProof(2, '已校正行', source: source, single: true);
    expect(checked.statusCode, 200, reason: checked.body);
    expect(jsonDecode(checked.body)['status'], 'checked');
    expect(calls, 1);

    final undone = await batch('undo', [
      {
        'page': 2,
        'revision': jsonDecode(checked.body)['revision'],
        'source': source
      }
    ]);
    expect(undone.statusCode, 200, reason: undone.body);
    expect(jsonDecode(undone.body)['pages'], [2]);
    final corrections = jsonDecode(
        (await http.get(api('$pdf/corrections?sha=$sha'), headers: headers))
            .body);
    expect(corrections['items'], isEmpty);
    expect((await allReviews())['items'], isEmpty);
  });

  test('stale source during model call conflicts and old drafts block proof',
      () async {
    await putCorrection(2, '旧校正', 'seed-before');
    final source = editToken(2);
    modelAnswer = jsonEncode(modelResponse(1, [
      {'line': 1, 'before': '旧校正', 'after': '新建议'}
    ]));
    modelEntered = Completer<void>();
    modelRelease = Completer<void>();
    final request = runProof(2, '旧校正', source: source, single: true);
    await modelEntered!.future.timeout(const Duration(seconds: 10));
    await putCorrection(2, '另一浏览器的新校正', 'seed-after');
    modelRelease!.complete();
    final stale = await request;
    expect(stale.statusCode, 409, reason: stale.body);
    expect(calls, 1);
    final staleItem = reviewItem((await allReviews())['items'], 2);
    expect(staleItem['status'], 'failed',
        reason: 'a stale response is retained as a failed attempt');
    expect(staleItem['changes'], isNull,
        reason: 'a stale response must not be stored as suggestions');

    final key = Uri.decodeComponent(pdf.substring(4));
    final bookId = PdfCorrections.bookId(app.db.getBook(key)!.record.fileMd5!);
    await app.db.writeTxn(() => app.db.db.execute('''
      INSERT OR REPLACE INTO web_state(state_key,state_value,revision)
      VALUES(?,?,1)
    ''', [
          'draft.${jsonEncode(['pdf-ocr', key, sha, '$bookId/3'])}',
          jsonEncode({'text': 'legacy draft'})
        ]));
    final blocked = await runProof(3, '旧版草稿页');
    expect(blocked.statusCode, 409, reason: blocked.body);
    expect(calls, 1,
        reason: 'legacy draft protection must reject before model dispatch');
  });
  test('a rejected suggestion restores an earlier hand edit across a reload',
      () async {
    modelAnswer = jsonEncode(modelResponse(1, [
      {'line': 1, 'before': '原文', 'after': '建议'}
    ]));
    final item = jsonDecode((await runProof(2, '原文')).body);
    final edit = await pageDraft(2, {
      'source': 'native',
      'revision': item['revision'],
      'base': '原文',
      'text': '建议',
      'choices': {'0': 'accept'},
      'manual': {'0': '手改'},
    });
    expect(edit.statusCode, 200);
    final row = reviewItem((await allReviews())['items'], 2);
    expect(row['changes'].single['manual'], '手改');
    final reject = await pageDraft(2, {
      'source': 'native',
      'revision': row['revision'],
      'base': '原文',
      'text': '手改',
      'choices': {'0': 'reject'},
      'manual': {'0': '手改'},
    });
    expect(reject.statusCode, 200);
    expect(jsonDecode(reject.body)['text'], '手改');
  });

  test(
      'saving one change carries the other suggestion over to the saved version',
      () async {
    modelAnswer = jsonEncode(modelResponse(2, [
      {'line': 1, 'before': '甲', 'after': '甲一'},
      {'line': 2, 'before': '乙', 'after': '乙二'},
    ]));
    final suggested = jsonDecode((await runProof(2, '甲\n乙')).body);
    final first = jsonDecode((await pageDraft(2, {
      'source': 'native',
      'revision': suggested['revision'],
      'base': '甲\n乙',
      'text': '甲一\n乙',
      'choices': {'0': 'accept'},
    }))
        .body);
    final saved = jsonDecode((await batch('save', [first])).body);
    expect(saved['pages'], [2]);
    final pending = reviewItem((await allReviews())['items'], 2);
    expect(pending['source'], editToken(2));
    expect(pending['changes'].single['line'], 1);
    expect(pending['base'], '甲一\n乙');
    expect(pending['dirty'], false);
    expect(jsonDecode((await batch('accept', [pending])).body)['pages'], [2]);
    final rest = reviewItem((await allReviews())['items'], 2);
    expect(rest['text'], '甲一\n乙二');
    expect(jsonDecode((await batch('save', [rest])).body)['pages'], [2]);
    final corr = jsonDecode(
        (await http.get(api('$pdf/corrections?sha=$sha'), headers: headers))
            .body);
    expect(corr['items'].single['data']['lines'].map((l) => l['text']),
        ['甲一', '乙二']);
    expect((await allReviews())['items'], isEmpty);
    expect(calls, 1);
  });

  test(
      'unmodified draft is eligible, disabling OCR in a second browser stops paid dispatch',
      () async {
    final back = jsonDecode((await pageDraft(2, {
      'source': 'native',
      'revision': '',
      'base': '甲',
      'text': '甲',
      'choices': {},
    }))
        .body);
    expect(back['dirty'], false);
    final validated = await runProof(2, '甲', revision: back['revision']);
    expect(validated.statusCode, 200, reason: validated.body);
    expect(calls, 1);
    await app.db.writeTxn(() => app.db.db.execute(
        "INSERT INTO web_state(state_key, state_value,revision) VALUES('ai-scene-off-v1.ocr','1',1)"));
    final blocked = await runProof(3, '乙', single: true);
    expect(blocked.statusCode, 403);
    expect(jsonDecode(blocked.body)['error'], 'scene_disabled');
    expect(calls, 1);
    expect((await allReviews())['items'], hasLength(1));
  });

  test(
      'a later cloud edit blocks just its page, a different file cannot receive the draft',
      () async {
    Future<Map> edit(int n, String text, [String revision = '']) async {
      final r = await pageDraft(n, {
        'source': 'native',
        'revision': revision,
        'base': '原页 $n',
        'text': text,
        'choices': {}
      });
      expect(r.statusCode, 200, reason: r.body);
      return jsonDecode(r.body);
    }

    final page1 = await edit(1, '本地编辑');
    final page2 = await edit(2, '本地第二页');
    final page3 = await edit(3, '另一人也开着的第三页');
    final newer = await edit(2, '另一浏览器继续编辑', page2['revision']);
    final applied = jsonDecode((await batch('save', [page1, page2])).body);
    expect(applied['conflicts'], [2]);
    expect(applied['pages'], [1]);
    expect(reviewItem((await allReviews())['items'], 2)['text'], newer['text']);
    expect(
        (await pageDraft(2, {
          'source': 'native',
          'base': '原页 2',
          'revision': page2['revision'],
          'text': '不应覆写',
          'choices': {}
        }))
            .statusCode,
        409);
    final key = Uri.decodeComponent(pdf.substring(4));
    await app.db.writeTxn(() => app.db.db.execute(
        "UPDATE books SET file_sha256='different' WHERE book_key=?", [key]));
    expect((await batch('save', [page3])).statusCode, 409);
    final other = jsonDecode(
        (await http.get(api('$pdf/review?sha=different'), headers: headers))
            .body);
    expect(other['items'], isEmpty);
    await app.db.writeTxn(() => app.db.db.execute(
        'UPDATE books SET file_sha256=? WHERE book_key=?', [sha, key]));
    expect(reviewItem((await allReviews())['items'], 3)['text'], page3['text']);
    expect(calls, 0);
  });

  test(
      '300 real PDF pages save in five receipts, leaving one changed page intact',
      () async {
    final bytes = pdfFixture(pages: 300);
    pdf = 'pdf/${Uri.encodeComponent('md5:${md5.convert(bytes)}')}';
    sha = sha256.convert(bytes).toString();
    final imported = await http.post(api('books/import'),
        headers: {...headers, 'x-filename': 'long.pdf'}, body: bytes);
    expect(imported.statusCode, 201);
    final refs = <Map>[];
    for (var n = 1; n <= 300; n++) {
      final updated = await pageDraft(n, {
        'source': 'native',
        'revision': '',
        'base': '合成原文 $n',
        'text': '修改后 $n',
        'choices': {}
      });
      expect(updated.statusCode, 200, reason: updated.body);
      final v = jsonDecode(updated.body);
      refs.add({'page': n, 'revision': v['revision'], 'source': v['source']});
    }
    final race = await pageDraft(129, {
      'source': 'native',
      'revision': refs[128]['revision'],
      'base': '合成原文 129',
      'text': '其他标签页又有修改',
      'choices': {}
    });
    expect(race.statusCode, 200);
    expect((await allReviews())['items'], hasLength(300));
    final bad = await batch('save', refs);
    expect(bad.statusCode, 400);
    final saved = <int>{}, skipped = <int>{};
    for (var n = 0; n < refs.length; n += 64) {
      final r = await batch('save', refs.skip(n).take(64).toList());
      expect(r.statusCode, 200, reason: r.body);
      final receipt = jsonDecode(r.body);
      saved.addAll((receipt['pages'] as List).cast<int>());
      skipped.addAll((receipt['conflicts'] as List).cast<int>());
    }
    expect(saved, hasLength(299));
    expect(skipped, {129});
    final last = (await allReviews())['items'].single;
    expect(last['text'], '其他标签页又有修改');
    final confirmed = await batch('save', [last]);
    expect(jsonDecode(confirmed.body)['pages'], [129]);
    final corrections = jsonDecode(
        (await http.get(api('$pdf/corrections?sha=$sha'), headers: headers))
            .body);
    expect(corrections['items'], hasLength(300));
    for (final item in corrections['items']) {
      final n = int.parse(item['id'].toString().split('/').last);
      expect(item['data']['lines'].single['text'],
          n == 129 ? '其他标签页又有修改' : '修改后 $n');
    }
    expect((await allReviews())['items'], isEmpty);
    expect(calls, 0);
  });
}
