import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/search/semantic_model.dart';
import 'package:anx_cloud_server/search/index_schedule.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_sync_core/epub_extractor.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'pdf_fixture.dart';

// All traffic goes to the ephemeral fixture. The original, pinned URI and
// request headers are inspected before changing the test transport destination.
class _FixtureClient extends http.BaseClient {
  _FixtureClient(this.port, this.urls);
  final int port;
  final List<Uri> urls;
  final delegate = http.Client();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest req) {
    urls.add(req.url);
    final local = http.Request('GET', Uri.http('127.0.0.1:$port', req.url.path))
      ..followRedirects = false
      ..headers.addAll(req.headers);
    return delegate.send(local);
  }

  @override
  void close() => delegate.close();
}

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer server;
  late Map<String, String> headers;
  late String base;
  final modelRoot = Platform.environment['ANX_TEST_MODELS'];
  final actual = modelRoot != null &&
      Platform.environment['ANX_LOCAL_MODELS_DIR'] == null &&
      Platform.environment['ANX_LOCAL_ENCODER'] == null;
  final bge = SemanticModel.bge.key, e5 = SemanticModel.e5.key;
  Uri url(String path) => Uri.parse('$base/api/$path');
  Future<void> start() async {
    app = AnxCloudApp(dataDir: dir.path);
    final device =
        await app.auth.issueDeviceToken(deviceName: 'fixture', platform: 'web');
    server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    base = 'http://127.0.0.1:${server.port}';
    headers = {
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'authorization': 'Bearer ${device.token}'
    };
  }

  Future<void> stop() async {
    await server.close(force: true);
    await app.close();
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('index_fixture_');
    await start();
  });
  tearDown(() async {
    await stop();
    await dir.delete(recursive: true);
  });
  Future<String> add(String name, List<int> bytes) async {
    final result = await http.post(url('books/import'),
        headers: {...headers, 'x-filename': name}, body: bytes);
    expect(result.statusCode, 201, reason: result.body);
    return jsonDecode(result.body)['bookKey'];
  }

  Future<http.Response> change(String action, String model,
      {String? key,
      int code = 200,
      Map<String, Object> options = const {}}) async {
    final result = await http.post(url('search/semantic'),
        headers: headers,
        body: jsonEncode({
          ...options,
          'action': action,
          'model': model,
          if (key != null) 'bookKey': key
        }));
    expect(result.statusCode, code, reason: result.body);
    return result;
  }

  Future<String?> advertised() async {
    final r = await http.get(url('services/config'), headers: headers);
    expect(r.statusCode, 200);
    return jsonDecode(r.body)['semanticModel'];
  }

  Future<Map> status([String? key]) async {
    final r = await http.get(
        url('search/semantic${key == null ? '' : '?bookKey=$key'}'),
        headers: headers);
    expect(r.statusCode, 200, reason: r.body);
    return jsonDecode(r.body);
  }

  Future<List> search(String q,
      {String? key,
      String? model,
      int code = 200,
      String scope = 'passages'}) async {
    final r = await http.get(
        url('search').replace(queryParameters: {
          'scope': scope,
          'q': q,
          if (key != null) 'bookKey': key,
          if (model != null) 'semanticModel': model
        }),
        headers: headers);
    expect(r.statusCode, code, reason: r.body);
    return jsonDecode(r.body)['hits'] ?? [];
  }

  Future<void> upload(SemanticModel model, {bool corrupt = false}) async {
    final name = model.name;
    final req =
        http.StreamedRequest('POST', url('search/semantic/import/${model.key}'))
          ..headers.addAll(headers)
          ..contentLength = model.modelBytes + model.tokenizerBytes;
    final reply = req.send();
    await req.sink.addStream(File('$modelRoot/$name/model.onnx').openRead());
    if (corrupt) {
      req.sink.add(List.filled(model.tokenizerBytes, 0));
    } else {
      await req.sink
          .addStream(File('$modelRoot/$name/tokenizer.json').openRead());
    }
    await req.sink.close();
    final response = await http.Response.fromStream(await reply);
    expect(response.statusCode, corrupt ? 400 : 200, reason: response.body);
  }

  test('status, metadata, pinning and model limits need no encoder', () async {
    expect((await http.get(url('search/semantic'))).statusCode, 401);
    expect((await status())['models'].length, 2);
    await change('select', 'other', code: 409);
    await change('remove', bge, code: 409);
    await search('missing', model: 'other', code: 409);
    final response = await http.post(url('search/semantic/import/$bge'),
        headers: headers, body: [1, 2, 3]);
    expect(response.statusCode, 400);
    final key = await add('fixture.txt', utf8.encode('第一章 河岸\n春天的草地上有清风。'));
    app.db.db.execute(
        "UPDATE books SET title='烟雨三月',author='落日先生',format='mobi' WHERE book_key=?",
        [key]);
    for (final term in ['烟雨', '落日先生']) {
      final hit = (await search(term, scope: 'books')).single;
      expect(hit['bookKey'], key);
      expect(hit['chapter'], '落日先生');
      expect(hit['format'], 'mobi');
      expect(hit['fileSha256'], isNotNull);
    }
    app.db.db
        .execute("UPDATE books SET file_sha256=NULL WHERE book_key=?", [key]);
    expect((await search('烟雨', scope: 'books')).single['fileSha256'], isNull);
  });
  test(
      'verified pair import, resume across restart, native ranges, switch, remove, stale edition',
      () async {
    final text = List.generate(
        48,
        (i) =>
            '第${i + 1}章 记录\n' +
            (i == 19
                ? '老张在荒原迷路，靠指南针辨别东南西北，最终回到了营地。'
                : '编号$i的画家在院里调色，用画笔记录眼前景象。')).join('\n');
    final key = await add('chapters.txt', utf8.encode(text));
    expect((await status())['selected'], 'off');
    await upload(SemanticModel.bge, corrupt: true);
    expect((await status())['models'].first['imported'], false);
    await upload(SemanticModel.bge);
    expect((await status())['selected'], 'off');
    await change('select', bge);
    final other = await add('second.txt', utf8.encode('第一章 寒风\n雪山上的雪莲。'));
    expect((await status())['batchSize'], 4);
    await change('batch', bge, options: {'batchSize': 3}, code: 409);
    for (final n in [2, 8, 16, 4, 2]) {
      await change('batch', bge, options: {'batchSize': n});
      expect((await status())['batchSize'], n);
    }
    await change('build', bge, options: {'selection': {}}, code: 400);
    await change('build', bge,
        options: {
          'selection': {key: 'stale'}
        },
        code: 409);
    final sha = app.db.getBook(key)!.fileSha256!;
    await change('build', bge, options: {
      'selection': {key: sha}
    });
    for (int i = 0; i < 500; i++) {
      final report = await status(key);
      if (!report['running'] || report['models'].first['done'] > 0) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await change('pause', bge);
    await app.fts.semantics.idle;
    final partial = (await status(key))['models'].first;
    expect(partial['done'], greaterThan(0));
    expect(partial['done'], lessThan(partial['total']));
    expect(await advertised(), isNull);
    await search('野外辨认方向', key: key, model: bge, code: 409);
    await stop();
    await start();
    expect((await status(key))['models'].first['done'], partial['done']);
    expect((await status())['batchSize'], 2);
    expect((await status())['paused'], true);
    var day = DateTime.utc(2027, 1, 1);
    final deferred = IndexSchedule(app.fts, clock: () => day);
    deferred.configure({
      'enabled': true,
      'revision': 0,
      'utcOffsetMinutes': 0,
      'time': '01:00',
      'mode': 'semantic'
    });
    day = day.add(const Duration(days: 1));
    await deferred.check();
    expect(deferred.status['last']['state'], 'interrupted');
    expect((await status(key))['models'].first['done'], partial['done']);
    expect((await status())['paused'], true);
    // Do not let the next real-clock restart run this synthetic day's job.
    // stop() only disarms the current timer, the schedule is persisted.
    deferred.configure({...deferred.status, 'enabled': false});
    expect(deferred.status['enabled'], isFalse);
    deferred.stop();
    expect((await status(other))['models'].first['done'], 0);
    await change('build', bge, key: key);
    await app.fts.semantics.idle;
    expect((await status())['paused'], false);
    expect(await advertised(), bge);
    await search('方向', key: other, model: bge, code: 409);
    final hits = await search('野外辨认方向', key: key, model: bge);
    final book = app.db.db.select(
        'SELECT rel_path,sha256 FROM blobs JOIN books ON file_sha256=sha256 WHERE book_key=?',
        [key]).single;
    final source =
        await extractEpub(app.blobStore.absolutePath(book['rel_path']));
    expect(hits.first['preview'], contains('指南针'));
    expect(hits.first['fileSha256'], book['sha256']);
    for (final hit in hits) {
      expect(source.singleWhere((s) => s.locator == hit['locator']).text,
          hit['preview']);
    }
    expect(hits.length, 20);
    final remaining = await http.get(
        url('search').replace(queryParameters: {
          'q': '野外辨认方向',
          'scope': 'passages',
          'bookKey': key,
          'semanticModel': bge,
          'offset': '20',
          'limit': '100',
        }),
        headers: headers);
    expect(remaining.statusCode, 200);
    final last = jsonDecode(remaining.body);
    expect(last['total'], greaterThan(20));
    expect(last['hasMore'], isFalse);
    expect(last['nextOffset'], isNull);
    final joined = [...hits, ...last['hits']];
    expect(joined, hasLength(last['total']));
    expect(joined.map((h) => h['entityKey']).toSet(), hasLength(joined.length));
    expect((await search('野外辨认方向', model: bge)).first['entityKey'],
        hits.first['entityKey']);
    print(
        'BGE resumed ${partial["done"]}/${partial["total"]}, native CFI + rank 1, scoped and global');
    await upload(SemanticModel.e5);
    await change('select', e5);
    await search('方向', model: bge, code: 409);
    await search('方向', model: e5, code: 409);
    await change('build', e5, options: {
      'selection': {key: sha, other: app.db.getBook(other)!.fileSha256!}
    });
    await app.fts.semantics.idle;
    expect((await status())['models'][1]['readyBooks'], 2);
    final multi = await search('野外辨认方向', model: e5, key: key);
    expect(multi.first['preview'], contains('指南针'));
    expect(multi.first['entityKey'], isNot(hits.first['entityKey']));
    await change('clear', e5, key: key);
    await search('方向', model: e5, key: key, code: 409);
    expect((await search('方向', model: e5, key: other)), isNotEmpty);
    await change('select', bge);
    await change('remove', e5);
    expect((await status(key))['selected'], bge);
    await change('rebuild', bge, key: key);
    await app.fts.semantics.idle;
    expect((await search('方向', model: bge)), isNotEmpty);
    app.db.db.execute('UPDATE books SET is_deleted=1 WHERE book_key=?', [key]);
    await search('方向', model: bge, code: 409);
    await app.fts.syncMetadataIndex();
    expect((await status())['models'].first['stored'], 0);
    app.db.db.execute('UPDATE books SET is_deleted=0 WHERE book_key=?', [key]);
    await change('build', bge, key: key);
    await app.fts.semantics.idle;
    final oldGeneration = app.db.generation;
    app.db.setMeta('pending_restore', '1');
    await stop();
    await start();
    expect(app.db.generation, isNot(oldGeneration));
    expect((await status())['models'].first['stored'], 0);
    await search('方向', model: bge, code: 409);
    await change('remove', bge);
    expect((await status())['selected'], 'off');
  },
      skip: actual
          ? false
          : 'Requires the two pinned ANX_TEST_MODELS pairs without a mount',
      timeout: const Timeout(Duration(minutes: 2)));
  test(
      'catalogue uses only the chosen semantic model and isolates failures and resumable editions',
      () async {
    final first = await add(
        'first.txt', utf8.encode('第一章 海边\n海上明月映在水面上。\n第二章 风铃\n夜雨中的风铃叮当作响。'));
    final second = await add('second.txt', utf8.encode('第一章 云海\n春天的草地上有清风。'));
    await upload(SemanticModel.bge);
    await change('select', bge);
    await change('build', bge, key: first);
    await app.fts.semantics.idle;
    Map book(String key) => (app.fts.catalog()['books'] as List)
        .singleWhere((b) => b['bookKey'] == key);
    expect(book(first)['keywords'], 'missing');
    expect(book(first)['semantic'], 'current');
    expect(book(second)['semantic'], 'missing');
    await change('clear', bge,
        key: first, code: 409, options: {'fileSha256': 'wrong-edition'});
    await change('clear', e5,
        key: first,
        code: 409,
        options: {'fileSha256': app.db.getBook(first)!.fileSha256!});
    expect(book(first)['semantic'], 'current');
    final sidecar = sqlite3.open('${app.db.dbPath}.semantic');
    addTearDown(sidecar.dispose);
    final id = sidecar
        .select('SELECT id FROM editions WHERE book=?', [first]).single['id'];
    sidecar.execute('DELETE FROM segments WHERE id=? AND n>=1', [id]);
    sidecar.execute('UPDATE editions SET done=1 WHERE id=?', [id]);
    expect(book(first)['semantic'], 'partial');
    expect(book(first)['done'], 1);
    expect(book(first)['total'], greaterThan(1));
    expect(app.fts.semantics.pending(SemanticModel.bge).keys, contains(first));
    await change('build', bge, key: first);
    await app.fts.semantics.idle;
    expect(book(first)['semantic'], 'current');
    final old = app.db.getBook(second)!.fileSha256;
    final broken = await app.blobStore.putBytes(utf8.encode('broken'),
        kind: 'book', originalFileName: 'b.epub');
    app.db.registerBlob(broken);
    app.db.db.execute('UPDATE books SET file_sha256=? WHERE book_key=?',
        [broken.sha256, second]);
    await change('build', bge, key: second);
    await app.fts.semantics.idle;
    expect((await status(first))['failed'], 0);
    expect((await status(first))['error'], isNull);
    expect(book(first)['semantic'], 'current');
    expect(book(second)['semantic'], 'failed');
    final task = app.fts.catalog()['tasks'].single;
    expect(task['kind'], bge);
    expect(task['failures'].single['bookKey'], second);
    expect(task['failures'].single['reason'], isNotEmpty);
    expect(app.fts.semantics.pending(SemanticModel.bge), isEmpty);
    app.db.setMeta('search_semantic_model', e5);
    expect(book(first)['semantic'], 'missing');
    expect(app.fts.catalog()['tasks'], isEmpty);
    app.db.setMeta('search_semantic_model', bge);
    expect(book(first)['semantic'], 'current');
    expect(app.fts.catalog()['tasks'], hasLength(1));
    app.db.db.execute('UPDATE books SET file_sha256=? WHERE book_key IN (?,?)',
        [old, first, second]);
    expect(book(first)['semantic'], 'stale');
    expect(book(second)['semantic'], 'missing');
    expect(app.fts.catalog()['tasks'], isEmpty);
    expect(app.fts.getStatus()['indexedBooks'], 0);
    await change('clear', bge,
        key: first,
        options: {'fileSha256': app.db.getBook(first)!.fileSha256!});
    expect(book(first)['semantic'], 'missing');
  }, skip: actual ? false : 'Requires the pinned BGE test files');

  test('daily semantic and combined builds process only pending editions',
      () async {
    final a = await add('first.txt', utf8.encode('第一章 春晓\n微风吹过校园里的桂花树。'));
    await upload(SemanticModel.bge);
    await change('select', bge);
    var now = DateTime.utc(2026, 12, 31, 1, 0);
    final schedule = IndexSchedule(app.fts, clock: () => now);
    addTearDown(schedule.stop);
    void configure(String mode) => schedule.configure({
          'revision': schedule.status['revision'],
          'mode': mode,
          'time': '01:15',
          'utcOffsetMinutes': 0,
          'enabled': true
        });
    Future<void> run(int semantic, int? keywords) async {
      now = DateTime.fromMillisecondsSinceEpoch(schedule.status['nextRunMs'],
          isUtc: true);
      await schedule.check();
      final last = schedule.status['last'];
      expect(last['state'], 'complete', reason: last.toString());
      expect(last['semantic'], semantic);
      expect(last['keywords'], keywords);
    }

    configure('semantic');
    await run(1, null);
    expect(app.fts.bookStatuses()[a], 'missing');
    await run(0, null);
    await add('second.txt', utf8.encode('第一章 夜雨\n春日细雨落在海面上。'));
    configure('both');
    await run(1, 2);
    expect(app.fts.bookStatuses().values, everyElement('current'));
    expect((await status())['models'].first['readyBooks'], 2);
    await run(0, 0);
    await change('clear', bge, key: a);
    await run(1, 0);
    expect((await status())['models'].first['readyBooks'], 2);
  }, skip: actual ? false : 'Requires the pinned BGE test files');
  test(
      'adjacent EPUB ranges use only the authorized completed semantic edition',
      () async {
    final key = await add(
        'chapters.txt',
        utf8.encode(
            '第一章 风景\n远方海上明月照着故乡。\n第二章 工具\n机器识别得到的完整页面。\n第三章 花园\n画家描绘蝴蝶和花朵。'));
    await upload(SemanticModel.bge);
    await change('select', bge);
    await change('build', bge, key: key);
    await app.fts.semantics.idle;
    expect(app.fts.bookStatuses()[key], 'missing');
    final found = await app.fts.searchBook(key, '机器识别', model: bge);
    final locator =
        found.firstWhere((h) => h.preview!.contains('机器识别')).locator;
    expect(locator, startsWith('epubcfi('));
    expect(app.fts.adjacentPassage(key, locator, -1, model: bge)!.preview,
        contains('海上明月'));
    expect(app.fts.adjacentPassage(key, locator, 1, model: bge)!.preview,
        contains('蝴蝶'));
    expect(app.fts.adjacentPassage(key, locator, 1, model: e5), isNull);
    expect(app.fts.adjacentPassage(key, locator, 1), isNull);
    expect(app.fts.bookStatuses()[key], 'missing');
    final replacement =
        await add('other.txt', utf8.encode('第一章 新版\n这里没有前一版的段落。'));
    app.db.db.execute('UPDATE books SET file_sha256=? WHERE book_key=?',
        [app.db.getBook(replacement)!.fileSha256, key]);
    expect(app.fts.adjacentPassage(key, locator, 1, model: bge), isNull);
  }, skip: actual ? false : 'Requires ANX_TEST_MODELS');

  test(
      'PDF OCR and correction invalidate the index before either search can see obsolete text',
      () async {
    final key = await add('sample.pdf', pdfFixture());
    await upload(SemanticModel.bge);
    await change('select', bge);
    await change('build', bge, key: key);
    await app.fts.semantics.idle;
    final result = await search('海上明月', key: key, model: bge);
    expect(result.first['locator'], 'epubcfi(/6/4)');
    final sha = app.db.getBook(key)!.fileSha256!;
    app.db.db.execute('''
      INSERT INTO pdf_ocr_work
        (book_key,file_sha256,revision,text_revision)
      VALUES(?,?,'done','recognized')
    ''', [key, sha]);
    app.db.db.execute('''
      INSERT INTO pdf_ocr_pages
        (book_key,file_sha256,page,revision,partial,data_json)
      VALUES(?,?,2,'recognized',0,?)
    ''', [
      key,
      sha,
      jsonEncode({
        'lines': [
          {
            'text': '机器识别得到的完整页面',
            'box': [0.0, 0.0, 1.0, 1.0]
          }
        ]
      })
    ]);
    await search('海上明月', key: key, model: bge, code: 409);
    expect(await search('海上明月', key: key), isEmpty);
    expect(await search('机器识别', key: key), isEmpty);
    expect(await app.fts.searchBook(key, '海上明月', model: bge), isEmpty);
    expect(app.fts.bookStatuses()[key], 'stale');
    expect(app.fts.semantics.running, false);
    await change('build', bge, key: key);
    await app.fts.semantics.idle;
    final ocr = await search('机器识别', key: key, model: bge);
    expect(ocr.first['preview'], contains('机器识别'));
    expect((await search('机器识别', key: key)).single['locator'], 'epubcfi(/6/4)');
    expect((await app.fts.searchBook(key, '机器识别', model: bge)).first.preview,
        contains('机器识别'));
    final id = jsonDecode(
        (await http.get(url('pdf/$key/corrections'), headers: headers))
            .body)['id'];
    final edit = await http.put(
        url('reading-data/corrections/${Uri.encodeComponent("$id/2")}'),
        headers: headers,
        body: jsonEncode({
          'data': {
            'lines': [
              {
                'text': '画家坐在窗前描绘蝴蝶',
                'box': [0, 0, 1, 1]
              }
            ]
          }
        }));
    expect(edit.statusCode, 200, reason: edit.body);
    await search('海上明月', key: key, model: bge, code: 409);
    expect((await search('机器识别', key: key)), isEmpty);
    expect((await search('海上明月', key: key)), isEmpty);
    expect(await app.fts.searchBook(key, '机器识别', model: bge), isEmpty);
    expect(app.fts.bookStatuses()[key], 'stale');
    await change('build', bge, key: key);
    await app.fts.semantics.idle;
    final hits = await search('描绘蝴蝶', key: key, model: bge);
    expect(hits.first['preview'], contains('蝴蝶'));
    expect(hits.every((h) => !h['preview'].contains('海上明月')), isTrue);
    expect(hits.every((h) => !h['preview'].contains('机器识别')), isTrue);
  },
      skip: actual && Platform.environment['ANX_PDF_TEST'] == '1'
          ? false
          : 'Requires ANX_TEST_MODELS, ANX_PDF_TEST=1 and Poppler');
  test(
      'explicit pinned download stays offline until requested, rejects external redirects, resumes and verifies both digests',
      () async {
    final files = app.fts.semantics.files;
    const m = SemanticModel.bge;
    final target = await HttpServer.bind('127.0.0.1', 0);
    final urls = <Uri>[];
    final paused = Completer<void>();
    final sent = Completer<void>();
    final ranges = <String?>[];
    final forwarded = <String?>[];
    var mode = 'redirect';
    final done = target.forEach((req) async {
      final res = req.response;
      final path = req.uri.path;
      final name = path.endsWith('.onnx') ? 'model.onnx' : 'tokenizer.json';
      ranges.add(req.headers.value('range'));
      forwarded.add(req.headers.value('authorization'));
      if (mode == 'redirect') {
        res.statusCode = 302;
        res.headers.set('location', 'https://unrelated.invalid/reject');
      } else if (mode == 'partial') {
        res.add(await File('$modelRoot/bge/model.onnx')
            .openRead(0, 65536)
            .fold<List<int>>([], (a, b) => a..addAll(b)));
        await res.flush();
        sent.complete();
        await paused.future;
      } else if (mode == 'wrong' && name == 'tokenizer.json') {
        res.add(List.filled(m.tokenizerBytes, 0));
      } else {
        final file = File('$modelRoot/bge/$name');
        final size = file.lengthSync();
        final offset = req.headers.value('range') == null ? 0 : 65536;
        if (offset > 0) {
          res.statusCode = 206;
          res.headers.set('content-range', 'bytes $offset-${size - 1}/$size');
        }
        res.contentLength = size - offset;
        await res.addStream(file.openRead(offset));
      }
      await res.close().catchError((_) => res);
    });
    void startLocal() =>
        files.start(m, client: () => _FixtureClient(target.port, urls));
    try {
      await status();
      expect(urls, isEmpty);
      startLocal();
      await files.idle;
      expect(urls.single.toString(),
          'https://huggingface.co/Xenova/bge-small-zh-v1.5/resolve/75c43b069aac4d136ba6bc1122f995fedcfd2781/onnx/model_quantized.onnx');
      expect(files.errors[m], isNotNull);
      mode = 'partial';
      startLocal();
      await sent.future.timeout(const Duration(seconds: 3));
      for (int i = 0; i < 200 && files.downloaded(m) < 65536; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await change('pauseDownload', bge);
      paused.complete();
      await files.idle;
      expect(files.downloaded(m), 65536);
      mode = 'wrong';
      startLocal();
      await files.idle;
      expect(ranges, contains('bytes=65536-'));
      expect(files.downloaded(m), m.modelBytes);
      expect(await files.available(m), false);
      expect(files.errors[m], isNotNull);
      mode = 'correct';
      startLocal();
      await files.idle;
      expect(await files.available(m), true);
      expect(files.downloaded(m), 0);
      expect(urls.last.toString(), '${m.source}tokenizer.json');
      expect(urls.every((uri) => uri.host == 'huggingface.co'), true);
      expect(forwarded.whereType<String>(), isEmpty);
      expect((await status())['selected'], 'off');
      print(
          'loopback requests=${urls.length} range=${ranges.whereType<String>().toList()} confirmed official pinned URIs, complete pair, no auto-selection');
    } finally {
      if (!paused.isCompleted) paused.complete();
      await target.close(force: true);
      await done;
    }
  },
      skip: actual
          ? false
          : 'Requires mounted test files at ANX_TEST_MODELS but no configured production mount');
}
