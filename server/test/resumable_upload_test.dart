import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/routes/import_results.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/library_backup.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

typedef Json = Map<String, dynamic>;

void main() {
  const id = 'a-synthetic-upload';
  const base = '/api/uploads/$id';
  const chunkSize = 8 << 20;
  late Directory root;
  late AnxCloudApp app;
  late Handler handler;
  late Map<String, String> headers;
  late String device;
  final original = utf8.encode('<FictionBook><body>初版</body></FictionBook>');
  final revised = utf8.encode('<FictionBook><body>新版</body></FictionBook>');
  String sha(List<int> data) => sha256.convert(data).toString();
  String key(List<int> data) => 'md5:${md5.convert(data)}';
  Json metadata(int size, {String purpose = 'import', Json? extra}) => {
        'purpose': purpose,
        'fileName': '合成.fb2',
        'sizeBytes': size,
        ...?extra,
      };
  Future<Json> send(String method, String path,
      {Object? body,
      Map<String, String>? auth,
      Map<String, String>? extra,
      int? status}) async {
    final response = await handler(Request(
        method, Uri.parse('http://localhost$path'),
        headers: {...(auth ?? headers), ...?extra},
        body: body is Map ? jsonEncode(body) : body));
    final data = await response.readAsString();
    if (status != null) {
      expect(response.statusCode, status, reason: '$method $path $data');
    } else {
      expect(response.statusCode, inInclusiveRange(200, 299),
          reason: '$method $path $data');
    }
    return jsonDecode(data) as Json;
  }

  Future<Json> part(int index, List<int> data,
          {String? hash,
          int? status,
          String path = base,
          Map<String, String>? auth}) =>
      send('PUT', '$path/parts/$index',
          body: data,
          auth: auth,
          extra: {'x-anx-chunk-sha256': hash ?? sha(data)},
          status: status);
  Future<Json> finish({String path = base, String state = 'completed'}) async {
    for (var n = 0; n < 12000; n++) {
      final result = await send('GET', path);
      if (result['state'] != 'processing') {
        expect(result['state'], state, reason: result.toString());
        return result;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('Background processing did not finish');
  }

  Future<void> start(List<int> data,
      {String path = base, String purpose = 'import', Json? extra}) async {
    await send('PUT', path,
        body: metadata(data.length, purpose: purpose, extra: extra));
    await part(0, data, path: path);
    await send('POST', '$path/commit', status: 202);
  }

  List<File> staged() => Directory(app.blobStore.tmpRoot)
      .listSync(recursive: true)
      .whereType<File>()
      .toList();
  Future<void> restart() async {
    await app.close();
    app = AnxCloudApp(dataDir: root.path);
    handler = app.buildHandler();
  }

  Future<void> seed({bool missing = false}) async {
    await send('POST', '/api/books/import',
        body: original, extra: {'x-filename': 'old.fb2'});
    final old = app.db.getBook(key(original))!;
    await app.db.writeTxn(() {
      final stamp =
          app.db.nextServerHlc(nodeId: 'reader', observe: old.record.maxHlc);
      app.db.upsertMergedBookInTxn(
          old.record.copyWith(
              lastReadPosition: 'location',
              readingPercentage: .6,
              progressHlc: stamp),
          sourceDevice: 'fixture');
      if (missing) {
        app.db.db.execute('UPDATE books SET file_sha256=NULL WHERE book_key=?',
            [key(original)]);
      }
    });
  }

  Future<Json> preview(List<int> data) async {
    await start(data, purpose: 'edition', extra: {
      'bookKey': key(original),
      'bookVersion': app.db.getBook(key(original))!.serverSeq,
    });
    final result = (await finish(state: 'preview'))['result'] as Json;
    expect(result.keys.where((name) => name.startsWith('_')), isEmpty);
    expect(result, isNot(contains('token')));
    return result;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('anx-resumable-upload-');
    app = AnxCloudApp(dataDir: root.path);
    final native = await app.auth
        .issueDeviceToken(deviceName: 'reader', platform: 'windows');
    device = native.deviceId;
    headers = {
      'authorization': 'Bearer ${native.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
    handler = app.buildHandler();
  });
  tearDown(() async {
    await app.close();
    await root.delete(recursive: true);
  });

  if (Platform.environment['ANX_LARGE_UPLOAD_TEST'] == '1') {
    test(
        'over 2 GiB resumes actual verified parts, commits once and serves the final PDF bytes',
        () async {
      final watch = Stopwatch()..start();
      final first = Uint8List(chunkSize);
      const text = 'BT /F1 14 Tf 50 700 Td (LargeBookMarker) Tj ET';
      final objects = [
        '<< /Type /Catalog /Pages 2 0 R >>',
        '<< /Type /Pages /Count 1 /Kids [3 0 R] >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
        '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
        '<< /Length ${text.length} >>\nstream\n$text\nendstream',
      ];
      var header = '%PDF-1.6\n';
      final offsets = <int>[];
      for (final (i, object) in objects.indexed) {
        offsets.add(header.length);
        header += '${i + 1} 0 obj\n$object\nendobj\n';
      }
      first.setAll(0, ascii.encode(header));
      const boundary = 2 << 30;
      final tail = ascii.encode('xref\n0 6\n0000000000 65535 f \n'
          '${offsets.map((o) => "${o.toString().padLeft(10, '0')} 00000 n \n").join()}'
          'trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n$boundary\n%%EOF\n');
      final size = boundary + tail.length;
      final parts = boundary ~/ chunkSize;
      final meta = metadata(size, extra: {'fileName': 'long.pdf'});
      await send('PUT', base, body: meta, status: 201);
      await part(parts, tail);
      await part(0, first);
      await restart();
      final receipt = await send('PUT', base, body: meta);
      expect((receipt['received'] as List).map((p) => p['index']), [0, parts]);
      await send('POST', '$base/commit', status: 409);
      final blank = Uint8List(chunkSize);
      final hash = sha(blank);
      for (var i = 1; i < parts; i++) {
        await part(i, blank, hash: hash);
        if (i % 64 == 0)
          print('verified ${i + 1} parts after ${watch.elapsed}');
      }
      await send('POST', '$base/commit', status: 202);
      var result = await send('GET', base);
      while (result['state'] == 'processing') {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        result = await send('GET', base);
      }
      expect(result['state'], 'completed', reason: result['message']);
      expect(staged(), isEmpty);
      final item = result['result'] as Json;
      final bookKey = item['bookKey'];
      final blob = app.db.getBlobBySha256(item['fileSha256'])!;
      final path = app.blobStore.absolutePath(blob['rel_path'] as String);
      expect(File(path).lengthSync(), size);
      await restart();
      expect((await send('POST', '$base/commit'))['result'], item);
      expect(app.db.listBooks(), hasLength(1));
      final response = await handler(Request(
          'GET', Uri.parse('http://localhost/api/books/$bookKey/original'),
          headers: {...headers, 'range': 'bytes=$boundary-'}));
      expect(response.statusCode, 206);
      expect(await response.read().expand((c) => c).toList(), tail);
      final rendered =
          await Process.run('pdftotext', ['-f', '1', '-l', '1', path, '-']);
      expect(rendered.exitCode, 0, reason: '${rendered.stderr}');
      expect(rendered.stdout, contains('LargeBookMarker'));
      print(
          'stored $size bytes in ${parts + 1} parts, tail ${tail.length}, reopened ${rendered.stdout.toString().trim()}, elapsed ${watch.elapsed}');
    }, timeout: const Timeout(Duration(minutes: 25)));
  }
  test(
      'resumable Markdown preserves the original and the verified receipt after restart',
      () async {
    final bytes = utf8.encode('# 标题\n<em>纯文本</em>末字');
    await start(bytes,
        extra: {'fileName': '合成.MarkDown', 'sha256': sha(bytes)});
    final result = await finish();
    expect(result['result']['format'], 'markdown');
    expect(result['result']['fileSha256'], sha(bytes));
    await restart();
    expect(await send('GET', base), result);
    expect(app.db.getBook(key(bytes))!.record.filePath, endsWith('.markdown'));
    expect(staged(), isEmpty);
  });

  test(
      'out-of-order transfers, lost replies and restarts keep one verified import',
      () async {
    final first = Uint8List(chunkSize)
      ..fillRange(0, chunkSize, 32)
      ..setAll(0, utf8.encode('<FictionBook><body>'));
    final last = utf8.encode('尾块</body></FictionBook>');
    final data = Uint8List(first.length + last.length)
      ..setAll(0, first)
      ..setAll(first.length, last);
    final meta = metadata(data.length, extra: {'sha256': sha(data)});
    expect((await send('PUT', base, body: meta))['chunkSize'], chunkSize);
    // Drop the reply. A restarted server must report the accepted bytes.
    await part(1, last);
    expect((await send('POST', '$base/commit', status: 409))['error'],
        'upload_incomplete');
    expect(app.db.listBooks(), isEmpty);
    final scratch =
        File(p.join(staged().single.parent.path, '.part-interrupted'));
    scratch.writeAsStringSync('unfinished');
    await restart();
    expect(scratch.existsSync(), isFalse);
    final resumed =
        await send('PUT', base, body: {...meta, 'chunkSize': chunkSize});
    expect(await send('PUT', base, body: meta), resumed);
    await send('PUT', base, body: {...meta, 'chunkSize': 500000}, status: 409);
    expect(resumed['received'], [
      {'index': 1, 'sha256': sha(last)}
    ]);
    final transports =
        await Future.wait([part(0, first), part(1, last), part(1, last)]);
    expect(transports, hasLength(3));
    expect((await send('GET', base))['received'], hasLength(2));
    expect(app.db.listBooks(), isEmpty);
    final seq = app.db.latestSeq;
    // The second commit races with the first and /books remains readable.
    await Future.wait([
      send('POST', '$base/commit'),
      send('POST', '$base/commit'),
      send('GET', '/api/books')
    ]);
    final done = await finish();
    expect(done['received'], hasLength(2));
    expect(done['result']['fileSha256'], sha(data));
    expect(app.db.latestSeq, seq + 1);
    expect(app.db.listBooks(), hasLength(1));
    expect(staged(), isEmpty);
    await restart();
    expect(await send('POST', '$base/commit'), done);
    expect(app.db.latestSeq, seq + 1);
    final stored = app.db.getBlobBySha256(sha(data))!;
    expect(
        sha(await File(app.blobStore.absolutePath(stored['rel_path'] as String))
            .readAsBytes()),
        sha(data));
    await send('DELETE', base);
    expect(app.db.listBooks(), hasLength(1));
    await start(data.sublist(0, original.length),
        path: '$base-retry', extra: {'sha256': sha(original)});
    expect((await finish(path: '$base-retry', state: 'failed'))['error'],
        'sha256_mismatch');
    await start(original);
    await finish();
    await start(original, path: '$base-copy');
    expect((await finish(path: '$base-copy'))['result']['alreadyExists'], true);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test(
      'bounds, per-part digests, conflicting metadata and durable corruption fail closed',
      () async {
    // Declaring a legal upper bound must never reserve the entire file.
    for (final m in [
      metadata((2 << 30) + 1),
      metadata((1 << 53) - 1),
      {...metadata(3), 'fileName': '${'x' * 1025}.fb2'},
      {...metadata((32 << 20) + 1), 'fileName': 'legal.TXT'},
    ]) {
      await send('PUT', base, body: m, status: 201);
      expect(staged(), isEmpty);
      await send('DELETE', base);
    }
    for (final size in [1 << 53, 1e100]) {
      final result = await send('PUT', base,
          body: {...metadata(3), 'sizeBytes': size}, status: 413);
      expect(result['error'], 'upload_size_unrepresentable');
    }
    final hugeName = metadata(3, extra: {'fileName': '${'字' * 5500}.fb2'});
    expect((await send('PUT', base, body: hugeName, status: 413))['error'],
        'upload_metadata_too_large');
    expect(staged(), isEmpty);
    for (final m in [
      metadata(0),
      metadata(-1),
      metadata(3, purpose: 'blob'),
      metadata(3, purpose: 'blob', extra: {
        'sha256': sha(original),
        'kind': 'book',
        'chunkSize': chunkSize
      }),
      for (final value in [
        null,
        499999,
        (16 << 20) + 1,
        500000.0,
        '500000',
        true
      ])
        metadata(3, extra: {'chunkSize': value}),
      metadata(3, purpose: 'edition'),
      {...metadata(3), 'fileName': '../x.fb2'},
      metadata(3, extra: {'bookKey': 'other'}),
      metadata(3, extra: {'sha256': '1234'}),
    ]) {
      await send('PUT', base, body: m, status: 400);
    }
    final meta = metadata(original.length);
    await send('PUT', base, body: meta);
    await send('PUT', base,
        body: {...meta, 'groupKey': 'group:other'}, status: 409);
    await part(1, original, status: 400);
    await part(0, original.sublist(1), status: 400);
    expect((await part(0, [...original, 0], status: 413))['error'],
        'upload_length_exceeded');
    await part(0, original, hash: sha(revised), status: 400);
    expect((await send('GET', base))['received'], isEmpty);
    expect(staged(), isEmpty);
    await part(0, original);
    expect((await part(0, revised, status: 409))['error'], 'chunk_conflict');
    await part(0, revised, hash: sha(original), status: 400);
    await staged().single.writeAsBytes(revised);
    await send('POST', '$base/commit');
    final failed = await finish(state: 'failed');
    expect(failed['error'], 'sha256_mismatch');
    expect(failed['status'], 400);
    expect(failed['received'], hasLength(1));
    expect(app.db.listBooks(), isEmpty);
    expect(staged(), isEmpty);
    await send('DELETE', base);
    expect((await send('GET', base, status: 404))['error'], 'upload_not_found');
    await start(original);
    await finish();
  });

  test('unwritable staging and interrupted input leave no acknowledged bytes',
      () async {
    await send('PUT', base, body: metadata(original.length));
    final blocked = File(p.join(app.blobStore.tmpRoot, 'uploads'))
      ..writeAsStringSync('full');
    expect(
        (await part(0, original, status: 507))['error'], 'upload_write_failed');
    expect((await send('GET', base))['received'], isEmpty);
    blocked.deleteSync();
    Stream<List<int>> interrupted() async* {
      yield original.sublist(0, 3);
      throw const HttpException('disconnected');
    }

    await send('PUT', '$base/parts/0',
        body: interrupted(),
        extra: {'x-anx-chunk-sha256': sha(original)},
        status: 400);
    expect((await send('GET', base))['received'], isEmpty);
    expect(staged(), isEmpty);
    await part(0, original);
    // The SQL transition persisted but the worker was killed before merging.
    app.db.db.execute("UPDATE uploads SET state='processing'");
    await restart();
    expect((await finish())['result']['bookKey'], key(original));
    expect(app.db.listBooks(), hasLength(1));
  });

  test('the original, folder and trash checks still apply to completed uploads',
      () async {
    await seed(missing: true);
    final version = app.db.getBook(key(original))!.serverSeq;
    await start(revised, extra: {'repairKey': key(original)});
    expect((await finish(state: 'failed'))['error'], 'different_edition');
    final missing = await send('PUT', '$base-group',
        body: metadata(revised.length, extra: {'groupKey': 'group:missing'}),
        status: 409);
    expect(missing['error'], 'group_changed');
    expect(app.db.getBook(key(original))!.serverSeq, version);
    expect(app.db.getBook(key(original))!.fileSha256, isNull);
    await start(original,
        path: '$base-repair', extra: {'repairKey': key(original)});
    expect((await finish(path: '$base-repair'))['result']['repaired'], true);
    final book = app.db.getBook(key(original))!;
    expect(book.record.lastReadPosition, 'location');
    await send('POST', '/api/books/trash', body: {
      'action': 'trash',
      'books': {key(original): book.record.deleteHlc.encode()},
    });
    expect(app.db.getBook(key(original))!.record.isDeleted, true);
    await start(original, path: '$base-trash');
    final trash = await finish(path: '$base-trash');
    expect(trash['result']['alreadyExists'], true);
    expect(app.db.getBook(key(original))!.record.isDeleted, true);
  });

  test(
      'edition preview survives restart; only explicit, identical confirmation is replayable',
      () async {
    await seed();
    final seq = app.db.latestSeq;
    final draft = await preview(revised);
    expect(draft['relation'], 'new');
    expect(draft['compatible'], true);
    expect(app.db.latestSeq, seq);
    expect(staged().single.path, endsWith('edition.fb2'));
    await send('POST', '$base/confirm',
        body: {'relation': 'repair'}, status: 409);
    expect((await send('POST', '$base/commit'))['state'], 'preview');
    await restart();
    expect((await finish(state: 'preview'))['result'], draft);
    final options = {'relation': 'new', 'copyProgress': true};
    await send('POST', '$base/confirm', body: options, status: 202);
    final done = await finish();
    expect(done['result']['bookKey'], key(revised));
    expect(done['result']['lastReadPosition'], 'location');
    expect(app.db.latestSeq, seq + 1);
    expect(await send('POST', '$base/confirm', body: options), done);
    await send('POST', '$base/confirm', body: {'relation': 'new'}, status: 409);
    expect(staged(), isEmpty);
    expect(app.db.listBooks(), hasLength(2));
  });

  test(
      'edition repair reuses the preview file and rejects changes after preview',
      () async {
    await seed(missing: true);
    final seq = app.db.latestSeq;
    expect((await preview(original))['relation'], 'repair');
    expect(app.db.latestSeq, seq);
    expect(staged().single.path, endsWith('edition.fb2'));
    await staged().single.writeAsBytes(revised);
    await send('POST', '$base/confirm', body: {'relation': 'repair'});
    expect((await finish(state: 'failed'))['error'], 'sha256_mismatch');
    expect(app.db.latestSeq, seq);
    await send('DELETE', base);
    await preview(original);
    await restart();
    await send('POST', '$base/confirm', body: {'relation': 'repair'});
    final result = (await finish())['result'];
    expect(result['repaired'], true);
    expect(result['lastReadPosition'], 'location');
    expect(result['fileSha256'], sha(original));
    expect(app.db.listBooks(), hasLength(1));
    expect(staged(), isEmpty);
  });

  test('same, duplicate, cancelled and expired previews never save an edition',
      () async {
    await seed();
    expect((await preview(original))['relation'], 'same');
    await send('POST', '$base/confirm', body: {'relation': 'new'}, status: 409);
    await send('DELETE', base);
    await preview(revised);
    await send('DELETE', base);
    expect(staged(), isEmpty);
    await preview(revised);
    app.db.db.execute('UPDATE uploads SET expires_at_ms=0');
    await send('POST', '$base/confirm', body: {'relation': 'new'}, status: 404);
    expect(app.db.listBooks(), hasLength(1));
    expect(staged(), isEmpty);
    await send('POST', '/api/books/import',
        body: revised, extra: {'x-filename': 'new.fb2'});
    expect((await preview(revised))['relation'], 'duplicate');
    await send('POST', '$base/confirm', body: {'relation': 'new'}, status: 409);
    expect(staged(), isEmpty);
  });

  test('native blobs verify full digest and reject binding a different edition',
      () async {
    await seed(missing: true);
    for (final (data, hash, error) in [
      (original, sha(revised), 'sha256_mismatch'),
      (revised, sha(revised), 'wrong_edition'),
    ]) {
      await start(data,
          purpose: 'blob',
          extra: {'sha256': hash, 'kind': 'book', 'bookKey': key(original)});
      expect((await finish(state: 'failed'))['error'], error);
      expect(app.db.getBook(key(original))!.fileSha256, isNull);
      await send('DELETE', base);
    }
    final seq = app.db.latestSeq;
    await start(original, purpose: 'blob', extra: {
      'sha256': sha(original),
      'kind': 'book',
      'bookKey': key(original)
    });
    final bound = (await finish())['result'];
    expect(bound['prevSeq'], seq);
    expect(bound['appliedSeq'], seq + 1);
    expect(app.db.getBook(key(original))!.fileSha256, sha(original));
    await send('DELETE', base);
    await start(revised,
        purpose: 'blob', extra: {'sha256': sha(revised), 'kind': 'book'});
    expect((await finish())['result']['sha256'], sha(revised));
    expect(app.db.listBooks(), hasLength(1));
    expect(app.db.getBlobBySha256(sha(revised)), isNotNull);
  });

  Future<Map<String, String>> webHeaders(String label) async {
    final login =
        await app.auth.createWebSession(deviceName: label, userAgent: 'test');
    return {
      'cookie': 'anx_session=${login.sessionToken}',
      'x-anx-client': 'web',
      'x-anx-device': login.deviceId,
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
  }

  test('a 1 MB Web import accepts two exact 500000 byte parts in parallel',
      () async {
    headers = await webHeaders('reader');
    const block = 500000;
    final data = Uint8List(2 * block)
      ..fillRange(0, 2 * block, 32)
      ..setAll(0, original);
    final first = Uint8List.sublistView(data, 0, block);
    final last = Uint8List.sublistView(data, block);
    final meta = metadata(data.length, extra: {'chunkSize': block});
    expect(
        (await send('PUT', base, body: meta, status: 201))['chunkSize'], block);
    await part(2, original, status: 400);
    await part(1, last.sublist(1), status: 400);
    await part(0, Uint8List(block + 1), status: 413);
    expect((await send('GET', base))['received'], isEmpty);
    final replies = await Future.wait([part(1, last), part(0, first)]);
    for (final reply in replies) {
      expect(reply['chunkSize'], block);
    }
    expect((await send('POST', '$base/commit'))['chunkSize'], block);
    final result = await finish();
    expect(result['result']['fileSha256'], sha(data));
    expect(await send('PUT', base, body: meta), result);
    await send('PUT', base, body: metadata(data.length), status: 409);
    expect(app.db.listBooks(), hasLength(1));
  });

  test('one Web upload admits eight concurrent streams and retries the ninth',
      () async {
    headers = await webHeaders('reader');
    const block = 500003;
    final bytes = Uint8List(block)..fillRange(0, block, 32);
    final hash = sha(bytes);
    final meta =
        metadata(block * 8 + original.length, extra: {'chunkSize': block});
    await send('PUT', base, body: meta);
    final ready = Completer<void>(), release = Completer<void>();
    var started = 0;
    Stream<List<int>> held() async* {
      yield bytes.sublist(0, 1);
      if (++started == 8) ready.complete();
      await release.future;
      yield Uint8List.sublistView(bytes, 1);
    }

    final uploads = Future.wait([
      for (var i = 0; i < 8; i++)
        send('PUT', '$base/parts/$i',
            body: held(), extra: {'x-anx-chunk-sha256': hash}),
    ]);
    try {
      await ready.future.timeout(const Duration(seconds: 5));
      expect((await part(8, original, status: 429))['error'], 'upload_busy');
      expect((await send('GET', base))['received'], isEmpty);
    } finally {
      release.complete();
      await uploads;
    }
    final done = await part(8, original);
    expect(done['received'], hasLength(9));
    expect(
        (await send('GET', '/api/uploads'))['records'].single['receivedBytes'],
        meta['sizeBytes']);
    // Reconcile a truncated full part without discarding the short tail.
    final broken = staged().singleWhere((f) => p.basename(f.path) == '2.chunk');
    await broken.writeAsBytes(bytes.sublist(1));
    await restart();
    final record = (await send('GET', '/api/uploads'))['records'].single;
    expect(record['chunkSize'], block);
    expect(record['receivedBytes'], block * 7 + original.length);
    final resumed = await send('PUT', base, body: meta);
    expect((resumed['received'] as List).map((part) => part['index']),
        [0, 1, 3, 4, 5, 6, 7, 8]);
    expect(await part(2, bytes), done);
  });

  test('Web edition preserves a 16 MiB part through preview and restart',
      () async {
    await seed();
    headers = await webHeaders('reader');
    const block = 16 << 20;
    final data = Uint8List(block + revised.length)
      ..fillRange(0, block, 32)
      ..setAll(block, revised);
    final meta = metadata(data.length, purpose: 'edition', extra: {
      'chunkSize': block,
      'bookKey': key(original),
      'bookVersion': app.db.getBook(key(original))!.serverSeq,
    });
    await send('PUT', base, body: meta);
    await part(1, revised);
    await part(0, Uint8List.sublistView(data, 0, block));
    await send('POST', '$base/commit', status: 202);
    expect((await finish(state: 'preview'))['chunkSize'], block);
    await restart();
    final record = (await send('GET', '/api/uploads'))['records'].single;
    expect(record['chunkSize'], block);
    expect(record['receivedBytes'], data.length);
    await send('POST', '$base/confirm', body: {'relation': 'new'}, status: 202);
    final result = await finish();
    expect(result['chunkSize'], block);
    expect(result['result']['fileSha256'], sha(data));
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('cookie, CSRF, native token rotation, generation and backup isolation',
      () async {
    final web =
        await app.auth.createWebSession(deviceName: 'web', userAgent: 'test');
    final cookie = {...headers}..remove('authorization');
    cookie['cookie'] = 'anx_session=${web.sessionToken}';
    await send('PUT', base,
        auth: cookie, body: metadata(original.length), status: 403);
    cookie['x-anx-client'] = 'web';
    await send('PUT', base,
        auth: cookie,
        body: metadata(original.length),
        extra: {'x-anx-device': device},
        status: 409);
    await send('PUT', base, auth: cookie, body: metadata(original.length));
    await part(0, original, auth: cookie);
    expect((await send('GET', base, status: 404))['error'], 'upload_not_found');
    await send('PUT', base, body: metadata(revised.length));
    await part(0, revised);
    await send('GET', base, extra: {'x-anx-generation': 'stale'}, status: 409);
    final backup = await app.db.createHotBackup(p.join(root.path, 'backups'));
    final copy = sqlite3.open(backup.path);
    try {
      expect(copy.select('SELECT * FROM uploads'), isEmpty);
    } finally {
      copy.dispose();
    }
    expect(staged(), hasLength(2));
    await app.auth.revokeDevice(web.deviceId);
    await send('GET', base, auth: cookie, status: 401);
    expect(staged(), hasLength(2));
    final next = await webHeaders('another web browser');
    final task =
        (await send('GET', '/api/uploads', auth: next))['records'].single;
    expect(task['id'], id);
    expect(task['receivedBytes'], original.length);
    final webReceipt = await send('GET', base, auth: next);
    expect(webReceipt['received'].single['sha256'], sha(original));
    expect(
        (await send('GET', base))['received'].single['sha256'], sha(revised));
    await send('GET', '/api/uploads', status: 403);
    await send('GET', '/api/import/results?source=shelf', status: 403);
    final replacement = await app.auth.issueDeviceToken(
        requestedDeviceId: device,
        deviceName: 'replacement',
        platform: 'windows');
    await send('GET', base, status: 401);
    headers['authorization'] = 'Bearer ${replacement.token}';
    await send('GET', base, status: 404);
    expect(staged(), hasLength(1));
    await send('PUT', base, body: metadata(original.length));
    await part(0, original);
    app.db.setMeta('generation', 'new-generation');
    headers['x-anx-generation'] = 'new-generation';
    await send('GET', base, status: 404);
    await send('GET', '/api/uploads', auth: next, status: 409);
    next['x-anx-generation'] = 'new-generation';
    await send('GET', base, auth: next, status: 404);
    expect((await send('GET', '/api/uploads', auth: next))['records'], isEmpty);
    await restart();
    expect(staged(), isEmpty);
    expect(app.db.listBooks(), isEmpty);
  });

  test(
      'another browser resumes only acknowledged Web chunks after logout and restart',
      () async {
    final a = await webHeaders('a'), b = await webHeaders('b');
    const block = 750001;
    final first = Uint8List(block)
      ..fillRange(0, block, 32)
      ..setAll(0, utf8.encode('<FictionBook><body>'));
    final last = utf8.encode('尾块</body></FictionBook>');
    final size = first.length + last.length;
    final meta =
        metadata(size, extra: {'groupKey': 'group:root', 'chunkSize': block});
    final proof = {
      'x-anx-upload-content': sha(utf8.encode('original content'))
    };
    await send('PUT', base, auth: a, body: meta, extra: proof);
    await part(1, last, auth: a);
    await send('PUT', '/api/uploads/private-blob-from-a',
        auth: a,
        body: metadata(original.length,
            purpose: 'blob', extra: {'sha256': sha(original), 'kind': 'book'}));
    await send('GET', '/api/uploads/private-blob-from-a', auth: b, status: 404);
    await send('GET', '/api/uploads',
        auth: b, extra: {'x-anx-library': 'another-library'}, status: 409);
    final pending =
        (await send('GET', '/api/uploads', auth: b))['records'].single;
    expect(pending['chunkSize'], block);
    expect(pending['receivedBytes'], last.length);
    expect(pending['state'], 'uploading');
    expect(pending['contentKey'], proof.values.single);
    expect(pending['target'], {'purpose': 'import', 'groupKey': 'group:root'});
    expect(jsonEncode(pending), isNot(contains(a['x-anx-device']!)));
    expect(
        (await send('GET', '/api/import/results?source=shelf',
            auth: b))['results'],
        isEmpty);
    await part(1, last, auth: b, status: 409);
    await send('PUT', base,
        auth: b,
        body: meta,
        extra: {'x-anx-upload-content': sha(original)},
        status: 409);
    await app.auth.revokeDevice(a['x-anx-device']!);
    await restart();
    await send('GET', '/api/uploads', auth: a, status: 401);
    final resumed = await send('GET', base, auth: b);
    expect(resumed['chunkSize'], block);
    expect(resumed['received'].single['sha256'], sha(last));
    for (final changed in [
      {...meta}..remove('chunkSize'),
      {...meta, 'chunkSize': block + 1}
    ]) {
      expect(
          (await send('PUT', base,
              auth: b, body: changed, extra: proof, status: 409))['error'],
          'upload_conflict');
    }
    expect(app.db.listBooks(), isEmpty);
    await send('PUT', base,
        auth: b, body: meta, extra: {...proof, 'if-match': '*'});
    final after = await part(0, first, auth: b);
    expect(after['received'], hasLength(2));
    await send('POST', '$base/commit', auth: b, status: 202);
    headers = b;
    final completed = await finish();
    final book = completed['result']['bookKey'];
    expect(app.db.getBook(book)!.fileSha256, sha([...first, ...last]));
    final c = await webHeaders('c');
    expect((await send('GET', base, auth: c))['result']['bookKey'], book);
    await send('POST', '$base/commit', auth: c);
    expect((await send('GET', '/api/uploads', auth: c))['records'], isEmpty);
    final report = (await send('GET', '/api/import/results?source=shelf',
            auth: c))['results']
        .single;
    expect(report['outcome'], 'imported');
    expect(report['bookKey'], book);
    expect(report['hasFile'], isTrue);
    expect(app.db.listBooks(), hasLength(1));
  });

  test(
      'a previous cloud schema upgrades server tasks and restores results, never a login or staged file',
      () async {
    final a = await webHeaders('old web');
    final pending = '/api/uploads/interrupted-upgrade';
    await send('PUT', pending, auth: a, body: metadata(revised.length));
    await part(0, revised, path: pending, auth: a);
    final direct = {
      'x-anx-upload-id': id,
      'x-filename': 'old.fb2',
      'x-anx-file-size': original.length.toString(),
    };
    await send('POST', '/api/books/import',
        auth: a, body: original, extra: direct);
    // Model the 2.1.3 storage shape: no Web generation annotations and
    // no import result table. Only server data is available on restart.
    app.db.db.execute('DROP TABLE web_import_results');
    app.db.db.execute(
        r"UPDATE uploads SET metadata=json_remove(metadata, '$._scope')");
    await restart();
    final b = await webHeaders('new web');
    await app.auth.revokeDevice(a['x-anx-device']!);
    await restart();
    final legacy =
        (await send('GET', '/api/uploads', auth: b))['records'].single;
    expect(legacy['receivedBytes'], revised.length);
    expect(legacy['chunkSize'], chunkSize);
    final resultPath = '/api/import/results?source=shelf';
    final prior = (await send('GET', resultPath, auth: b))['results'].single;
    expect(prior['fileName'], 'old.fb2');
    expect(prior['outcome'], 'imported');
    expect(prior['hasFile'], isTrue);
    await send('POST', '/api/books/import',
        auth: b, body: original, extra: direct);
    expect((await send('GET', resultPath, auth: b))['results'], hasLength(1));
    await send('POST', '/api/books/import',
        auth: b,
        body: original,
        extra: {...direct, 'x-anx-upload-id': 'another-web-import-id'});
    final before = (await send('GET', resultPath, auth: b))['results'];
    expect(before, hasLength(2));
    expect(before.first['outcome'], 'duplicate');
    final recovery =
        await Directory.systemTemp.createTemp('anx-upload-restore-');
    try {
      final backup = p.join(recovery.path, 'backup');
      final target = p.join(recovery.path, 'restored');
      await LibraryBackup.create(app.db, backup);
      await LibraryBackup.restore(backup, target);
      final previous = app;
      final previousHandler = handler;
      app = AnxCloudApp(dataDir: target);
      handler = app.buildHandler();
      try {
        expect(app.db.generation, isNot(b['x-anx-generation']));
        await send('GET', resultPath, auth: b, status: 401);
        final c = await webHeaders('fresh web login');
        expect((await send('GET', resultPath, auth: c))['results'], before);
        expect(
            (await send('GET', '/api/uploads', auth: c))['records'], isEmpty);
        await send('GET', pending, auth: c, status: 404);
        expect(app.db.listBooks().single.fileSha256, sha(original));
        final blob = app.db.getBlobBySha256(sha(original))!;
        expect(
            File(app.blobStore.absolutePath(blob['rel_path'] as String))
                .readAsBytesSync(),
            original);
      } finally {
        await app.close();
        app = previous;
        handler = previousHandler;
      }
    } finally {
      await recovery.delete(recursive: true);
    }
    app.db.db.execute('UPDATE uploads SET expires_at_ms=0');
    expect((await send('GET', '/api/uploads', auth: b))['records'], isEmpty);
    await send('PUT', pending,
        auth: b,
        body: metadata(revised.length),
        extra: {'if-match': '*'},
        status: 404);
    expect((await send('GET', resultPath, auth: b))['results'], before);
  });

  if (Platform.environment['ANX_UPLOAD_TEXT_LIMIT'] == '1') {
    test(
        'large TXT scan, resumable edition preview and explicit confirmation preserve source and chapter tail',
        () async {
      final inbox = Directory(p.join(root.path, 'inbox'))..createSync();
      final file = File(p.join(inbox.path, 'unbroken.txt'));
      final block = Uint8List(chunkSize)..fillRange(0, chunkSize, 97);
      final output = file.openWrite();
      output.add(utf8.encode('第一章 测试\r\n'));
      for (var n = 0; n < 4; n++) output.add(block);
      output.add(utf8.encode('终点🏮\r\n第二章 末章\n扫描尾标'));
      await output.close();
      file.setLastModifiedSync(
          DateTime.now().subtract(const Duration(minutes: 1)));
      await app.close();
      app = AnxCloudApp(dataDir: root.path, importDir: inbox.path);
      handler = app.buildHandler();
      headers = await webHeaders('reader');
      final selection =
          (await send('POST', '/api/import/scan'))['items'].single;
      expect(selection['status'], 'ready');
      expect(app.db.listBooks(), isEmpty);
      final scanned = await send('POST', '/api/import/selected',
          body: selection, status: 201);
      final oldKey = scanned['bookKey'];
      expect(oldKey, 'md5:${await md5.bind(file.openRead()).first}');
      Future<void> check(String key, String tail) async {
        final bytes = await handler(Request(
            'GET', Uri.parse('http://localhost/api/books/$key/file'),
            headers: headers));
        expect(bytes.statusCode, 200);
        final epub = ZipDecoder()
            .decodeBytes(await bytes.read().expand((c) => c).toList());
        final ncx = utf8.decode(epub.findFile('OEBPS/toc.ncx')!.content);
        expect('<navPoint '.allMatches(ncx), hasLength(2));
        final pages = epub.files
            .where((f) => f.isFile && f.name.endsWith('.xhtml'))
            .toList();
        var chars = 0;
        var found = false;
        for (var n = 0; n < pages.length; n++) {
          final page =
              utf8.decode(epub.findFile('OEBPS/xhtml/$n.xhtml')!.content);
          chars += 'a'
              .allMatches(page.substring(
                  page.indexOf('<body>'), page.indexOf('</body>')))
              .length;
          if (page.contains('终点🏮')) found = true;
          if (n == pages.length - 1) expect(page, contains(tail));
        }
        expect(chars, 32 << 20);
        expect(found, isTrue);
        final raw = await handler(Request(
            'GET', Uri.parse('http://localhost/api/books/$key/original'),
            headers: headers));
        expect(raw.statusCode, 200);
        expect(await sha256.bind(raw.read()).first,
            await sha256.bind(file.openRead()).first);
        print(
            'read back ${await file.length()} source bytes, ${pages.length} XHTML resources, $chars body markers, $tail');
      }

      await check(oldKey, '扫描尾标');
      Future<Json> currentText() async =>
          (await send('GET', '/api/import/results?source=scan'))['results']
              .single;
      expect((await currentText())['hasTextSource'], isTrue);
      final raw = app.db.db.select(
          'SELECT rel_path FROM book_sources JOIN blobs USING(sha256) WHERE book_key=?',
          [oldKey]).single;
      await File(app.blobStore.absolutePath(raw['rel_path'])).delete();
      expect((await currentText())['hasFile'], isTrue);
      expect((await currentText())['hasTextSource'], isFalse);
      await file.writeAsString('换版尾标', mode: FileMode.append);
      final meta = metadata(file.lengthSync(), purpose: 'edition', extra: {
        'fileName': 'new.txt',
        'bookKey': oldKey,
        'bookVersion': app.db.getBook(oldKey)!.serverSeq,
      });
      await send('PUT', base, body: meta);
      final input = await file.open();
      try {
        for (var n = 0; n * chunkSize < file.lengthSync(); n++) {
          await part(n, await input.read(chunkSize));
        }
      } finally {
        await input.close();
      }
      await send('POST', '$base/commit', status: 202);
      final draft = await finish(state: 'preview');
      expect(draft['result']['compatible'], false);
      expect(app.db.listBooks(), hasLength(1));
      await restart();
      await send('POST', '$base/confirm',
          body: {'relation': 'new'}, status: 202);
      final fresh = await finish();
      await check(fresh['result']['bookKey'], '换版尾标');
      expect(app.db.listBooks(), hasLength(2));
      expect(
          (await send('GET', '/api/import/results?source=scan'))['results']
              .single['outcome'],
          'imported');
      expect(
          (await send('GET', '/api/import/results?source=shelf'))['results']
              .single['outcome'],
          'edition');
      expect(staged(), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 5)));
  }

  test(
      'scan results contain only file names, stay separate and do not transfer the inbox selection',
      () async {
    final inbox = Directory(p.join(root.path, 'private-inbox'))..createSync();
    final file = File(p.join(inbox.path, 'test.fb2'))
      ..writeAsBytesSync(original);
    file.setLastModifiedSync(
        DateTime.now().subtract(const Duration(minutes: 1)));
    await app.close();
    app = AnxCloudApp(dataDir: root.path, importDir: inbox.path);
    handler = app.buildHandler();
    final a = await webHeaders('a'), b = await webHeaders('b');
    final item =
        (await send('POST', '/api/import/scan', auth: a))['items'].single;
    final selection = {'name': item['name'], 'version': item['version']};
    await send('POST', '/api/import/selected',
        auth: a, body: selection, status: 201);
    final report = (await send('GET', '/api/import/results?source=scan',
            auth: b))['results']
        .single;
    expect(report['fileName'], 'test.fb2');
    expect(report['outcome'], 'imported');
    expect(report['hasFile'], isTrue);
    final blob = app.db.getBlobBySha256(sha(original))!;
    await File(app.blobStore.absolutePath(blob['rel_path'] as String)).delete();
    final missing =
        await send('GET', '/api/import/results?source=scan', auth: b);
    expect(missing['results'].single['hasFile'], isFalse);
    expect(jsonEncode(report), isNot(contains(inbox.path)));
    expect(jsonEncode(report), isNot(contains(item['version'])));
    await send('POST', '/api/import/selected',
        auth: b, body: selection, status: 409);
    final changed =
        await send('GET', '/api/import/results?source=scan', auth: b);
    expect(changed['results'].first['errorCode'], 'inbox_changed');
    expect(
        (await send('GET', '/api/import/results?source=shelf',
            auth: b))['results'],
        isEmpty);
    expect(app.db.listBooks(), hasLength(1));
  });

  test(
      'import history survives old-schema upgrade and pages without skipping concurrent arrivals',
      () async {
    final web = await webHeaders('reader');
    await seed();
    for (var n = 0; n < 105; n++) {
      ImportResults.save(
          app.db, '/private/inbox/$n.fb2', {'bookKey': key(original)},
          finishedAt: n ~/ 10);
    }
    app.db.db.execute('ALTER TABLE web_import_results DROP COLUMN error_code');
    await restart();
    ImportResults.save(
        app.db, r'C:\private\folder\server.fb2', {'error': 'invalid_book'},
        source: 'scan');
    app.db.db.execute(
        "UPDATE books SET title='Changed', is_deleted=1, file_sha256=NULL");
    final shelf =
        await send('GET', '/api/import/results?source=shelf', auth: web);
    expect(shelf['limit'], 100);
    expect(shelf['results'], hasLength(100));
    expect(shelf['results'].first['fileName'], '104.fb2');
    expect(shelf['results'].first['title'], 'Changed');
    expect(shelf['results'].first['isDeleted'], isTrue);
    expect(shelf['results'].first['hasFile'], isFalse);
    expect(shelf['results'].last['fileName'], '5.fb2');
    ImportResults.save(app.db, 'new.fb2', {'bookKey': key(original)});
    await restart();
    final older = await send(
        'GET', '/api/import/results?source=shelf&before=${shelf['nextCursor']}',
        auth: web);
    expect(older['nextCursor'], isNull);
    expect((older['results'] as List).map((e) => e['fileName']),
        ['4.fb2', '3.fb2', '2.fb2', '1.fb2', '0.fb2']);
    await send('GET', '/api/import/results?source=shelf&before=x',
        auth: web, status: 400);
    final scan = (await send('GET', '/api/import/results?source=scan',
            auth: web))['results']
        .single;
    expect(scan['fileName'], 'server.fb2');
    expect(scan['outcome'], 'failed');
    expect(scan['errorCode'], 'invalid_book');
    expect(scan.containsKey('bookKey'), isFalse);
    expect(app.db.db.select('SELECT file_name FROM web_import_results'),
        hasLength(107));
    expect(
        app.db.db.select(
            "SELECT 1 FROM web_import_results WHERE file_name LIKE '%private%'"),
        isEmpty);
  });

  test(
      'a Web preview is not an import and only a fresh confirmation can save an edition',
      () async {
    await seed();
    final a = await webHeaders('first'), b = await webHeaders('second');
    headers = a;
    expect((await preview(revised))['relation'], 'new');
    await app.auth.revokeDevice(a['x-anx-device']!);
    await restart();
    final records = (await send('GET', '/api/uploads', auth: b))['records'];
    expect(records.single['target']['purpose'], 'edition');
    expect(records.single['target']['bookKey'], key(original));
    expect(records.single['state'], 'preview');
    expect(
        (await send('GET', '/api/import/results?source=shelf',
            auth: b))['results'],
        isEmpty);
    expect(app.db.listBooks(), hasLength(1));
    expect((await send('GET', base, auth: b))['result']['relation'], 'new');
    await send('POST', '$base/confirm',
        auth: b, body: {'relation': 'new'}, status: 202);
    headers = b;
    await finish();
    expect(app.db.listBooks(), hasLength(2));
    final result = (await send('GET', '/api/import/results?source=shelf',
            auth: b))['results']
        .single;
    expect(result['outcome'], 'edition');
    expect(result['bookKey'], key(revised));
  });

  test('a revoked Web stream cannot finish under a later browser’s login',
      () async {
    final a = await webHeaders('sending'), b = await webHeaders('new');
    final meta = metadata(original.length);
    await send('PUT', base, auth: a, body: meta);
    final entered = Completer<void>(), proceed = Completer<void>();
    Stream<List<int>> held() async* {
      yield original.sublist(0, 3);
      entered.complete();
      await proceed.future;
      yield original.sublist(3);
    }

    final pending = send('PUT', '$base/parts/0',
        body: held(),
        auth: a,
        extra: {'x-anx-chunk-sha256': sha(original)},
        status: 404);
    await entered.future;
    try {
      await app.auth.revokeDevice(a['x-anx-device']!);
      expect(
          (await send('GET', '/api/uploads', auth: b))['records']
              .single['receivedBytes'],
          0);
      expect(
          (await send('PUT', base, auth: b, body: meta, status: 409))['error'],
          'upload_busy');
    } finally {
      proceed.complete();
      await pending;
    }
    expect((await send('GET', base, auth: b))['received'], isEmpty);
    expect(
        (await send('GET', '/api/import/results?source=shelf',
            auth: b))['results'],
        isEmpty);
    expect(app.db.listBooks(), isEmpty);
    await send('PUT', base, auth: b, body: meta);
    await part(0, original, auth: b);
    await send('POST', '$base/commit', auth: b, status: 202);
    headers = b;
    await finish();
    expect(app.db.listBooks().single.fileSha256, sha(original));
  });

  test('cancel or revoke while a part is arriving cannot publish it', () async {
    for (final revoke in [false, true]) {
      await send('PUT', base, body: metadata(original.length));
      final entered = Completer<void>();
      final proceed = Completer<void>();
      Stream<List<int>> held() async* {
        yield original.sublist(0, 3);
        entered.complete();
        await proceed.future;
        yield original.sublist(3);
      }

      final pending = send('PUT', '$base/parts/0',
          body: held(),
          extra: {'x-anx-chunk-sha256': sha(original)},
          status: 404);
      await entered.future;
      if (revoke) {
        await app.auth.revokeDevice(device);
      } else {
        await send('DELETE', base);
        await send('PUT', base, body: metadata(original.length));
      }
      proceed.complete();
      await pending;
      if (!revoke) expect((await send('GET', base))['received'], isEmpty);
      expect(staged(), isEmpty);
      expect(app.db.listBooks(), isEmpty);
    }
  });

  test(
      'small raw POST returns a normal book and a separately queryable durable receipt',
      () async {
    final direct = {
      'x-anx-upload-id': id,
      'x-filename': 'small.fb2',
      'x-anx-file-size': '${original.length}'
    };
    await send('POST', '/api/books/import',
        body: original.sublist(1), extra: direct, status: 400);
    await send('GET', base, status: 404);
    final book = await send('POST', '/api/books/import',
        body: original, extra: direct, status: 201);
    expect(book['bookKey'], key(original));
    final seq = app.db.latestSeq;
    await restart();
    final done = await finish();
    expect(done['received'], isEmpty);
    expect(done['result'], book);
    await send('POST', '/api/books/import',
        body: revised, extra: direct, status: 409);
    expect(
        await send('POST', '/api/books/import', body: original, extra: direct),
        book);
    expect(app.db.latestSeq, seq);
    await send('DELETE', base);
    final again =
        await send('POST', '/api/books/import', body: original, extra: direct);
    expect(again['alreadyExists'], true);
    expect((await finish())['result'], again);
    expect(app.db.latestSeq, seq);
  });
  test(
      'a missing or truncated acknowledged part is requested again after restart',
      () async {
    await send('PUT', base, body: metadata(original.length));
    for (final (state, truncate) in [
      ('uploading', true),
      ('uploading', false),
      ('processing', false),
      ('blocked', true),
    ]) {
      await part(0, original);
      app.db.db.execute('UPDATE uploads SET state=?', [state]);
      final file = staged().single;
      if (truncate) {
        file.writeAsBytesSync(original.sublist(1));
      } else {
        file.deleteSync();
      }
      await restart();
      final restored = await send('GET', base);
      expect(restored['state'], 'uploading');
      expect(restored['received'], isEmpty);
      expect(staged(), isEmpty);
      await send('POST', '$base/commit', status: 409);
    }
    await part(0, original);
    await send('POST', '$base/commit');
    expect((await finish())['result']['fileSha256'], sha(original));
  });

  test(
      'a failed final receipt rolls back the book, blob registration and sequence together',
      () async {
    final seq = app.db.latestSeq;
    app.db.db.execute("""
      CREATE TEMP TRIGGER reject_receipt BEFORE UPDATE OF state ON uploads
      WHEN NEW.state='completed' BEGIN SELECT RAISE(ABORT,'storage unavailable'); END;
    """);
    await start(original);
    final failure = await finish(state: 'failed');
    expect(failure['status'], 507);
    expect(failure['error'], 'upload_write_failed');
    expect(app.db.latestSeq, seq);
    expect(app.db.getBlobBySha256(sha(original)), isNull);
    expect(app.db.listBooks(), isEmpty);
    app.db.db.execute('DROP TRIGGER reject_receipt');
    await send('DELETE', base);
    await start(original);
    expect((await finish())['result']['fileSha256'], sha(original));
    expect(app.db.latestSeq, seq + 1);
  });

  test('a stale preview cannot save after the old book changes', () async {
    await seed();
    await preview(revised);
    final source = app.db.getBook(key(original))!;
    await send('POST', '/api/books/trash', body: {
      'action': 'trash',
      'books': {key(original): source.record.deleteHlc.encode()},
    });
    final seq = app.db.latestSeq;
    await send('POST', '$base/confirm', body: {'relation': 'new'});
    expect((await finish(state: 'failed'))['error'], 'edition_changed');
    expect(app.db.getBook(key(revised)), isNull);
    expect(app.db.latestSeq, seq);
    expect(staged(), isEmpty);
  });

  test('a revoked device cannot finish after background processing starts',
      () async {
    // A queued task has enough time to lose its credentials between the
    // final part and the actual SQLite transaction. Trigger the same change
    // just before the transaction checks its receipt, without a timing race.
    final seq = app.db.latestSeq;
    app.db.db.execute("""
      CREATE TEMP TRIGGER revoke_during_import AFTER INSERT ON books
      BEGIN UPDATE devices SET revoked_at_ms=1; END;
    """);
    await start(original);
    final failure = await finish(state: 'failed');
    expect(failure['error'], 'upload_not_found');
    expect(app.db.listBooks(), isEmpty);
    expect(app.db.latestSeq, seq);
    expect(app.db.getBlobBySha256(sha(original)), isNull);
    // The trigger itself rolled back, so the original session still works.
    await send('GET', '/api/books');
  });

  test('two simultaneous writes to one part cannot replace an accepted file',
      () async {
    await send('PUT', base, body: metadata(original.length));
    Future<Response> submit(List<int> data) async =>
        await handler(Request('PUT', Uri.parse('http://localhost$base/parts/0'),
            headers: {...headers, 'x-anx-chunk-sha256': sha(data)},
            body: data));
    final replies = await Future.wait([submit(original), submit(revised)]);
    expect(replies.map((response) => response.statusCode),
        unorderedEquals([200, 409]));
    final winner = replies.first.statusCode == 200 ? original : revised;
    final receipt = await send('GET', base);
    expect(receipt['received'], [
      {'index': 0, 'sha256': sha(winner)}
    ]);
    expect(await staged().single.readAsBytes(), winner);
    await send('POST', '$base/commit');
    expect((await finish())['result']['fileSha256'], sha(winner));
    expect(app.db.listBooks(), hasLength(1));
  });

  test('a paused import never lands in a recreated namesake on another device',
      () async {
    final other =
        await app.auth.issueDeviceToken(deviceName: 'other', platform: 'web');
    final peer = {...headers, 'authorization': 'Bearer ${other.token}'};
    Future<Json> create() => send('POST', '/api/groups',
        auth: peer, body: {'name': '资料', 'shelf': 'book'}, status: 201);
    final old = await create();
    final group = old['groupKey'] as String;
    final target = {'groupKey': group, 'groupCreatedAt': old['createTimeIso']};
    final meta = metadata(original.length, extra: target);
    await send('PUT', base, body: meta);
    await part(0, original);
    await restart();
    await send('PATCH', '/api/groups/${Uri.encodeComponent(group)}',
        auth: peer, body: {'hlc': old['hlc'], 'name': '旧资料'});
    final replacement = await create();
    expect(replacement['groupKey'], group);
    expect(replacement['createTimeIso'], isNot(old['createTimeIso']));
    final before = app.db.latestSeq;
    // A resumed PUT and a first request from a delayed queue both detect it.
    for (final path in [base, '$base-delayed']) {
      expect((await send('PUT', path, body: meta, status: 409))['error'],
          'group_changed');
    }
    final query = Uri(queryParameters: {
      'groupKey': group,
      'groupCreatedAt': old['createTimeIso'] as String,
    }).query;
    expect(
        (await send('POST', '/api/books/import?$query',
            extra: {
              'x-anx-upload-id': '$id-direct',
              'x-filename': 'plain.fb2',
              'x-anx-file-size': '${original.length}'
            },
            body: original,
            status: 409))['error'],
        'group_changed');
    // Bypassing the client's resume check is still safe at finalization.
    await send('POST', '$base/commit');
    expect((await finish(state: 'failed'))['error'], 'group_changed');
    expect(app.db.latestSeq, before);
    expect(app.db.listBooks(), isEmpty);
    await start(original, path: '$base-fresh', extra: {
      'groupKey': group,
      'groupCreatedAt': replacement['createTimeIso'],
    });
    expect((await finish(path: '$base-fresh'))['result']['groupKey'], group);
  });

  test('legacy direct uploads pin the destination before consuming a slow body',
      () async {
    final folder = await send('POST', '/api/groups',
        body: {'name': '原夹', 'shelf': 'book'}, status: 201);
    final group = folder['groupKey'] as String;
    final entered = Completer<void>();
    final proceed = Completer<void>();
    Stream<List<int>> delayed() async* {
      yield original.sublist(0, 2);
      entered.complete();
      await proceed.future;
      yield original.sublist(2);
    }

    final pending = send(
        'POST', '/api/books/import?groupKey=${Uri.encodeComponent(group)}',
        body: delayed(), extra: {'x-filename': 'sample.fb2'}, status: 409);
    await entered.future;
    await send('DELETE', '/api/groups/${Uri.encodeComponent(group)}',
        body: {'hlc': folder['hlc']});
    await send('POST', '/api/groups',
        body: {'name': '原夹', 'shelf': 'book'}, status: 201);
    proceed.complete();
    expect((await pending)['error'], 'group_changed');
    expect(app.db.listBooks(), isEmpty);
    expect(staged(), isEmpty);
    // A legacy null creation time is different from any re-created folder.
    app.db.db.execute(
        'UPDATE groups SET create_time_iso=NULL WHERE group_key=?', [group]);
    await start(original, extra: {'groupKey': group, 'groupCreatedAt': ''});
    expect((await finish())['result']['groupKey'], group);
  });

  test('a full database that cannot save even a failure does not retry on GET',
      () async {
    app.db.db.execute("""
      CREATE TEMP TRIGGER reject_outcome BEFORE UPDATE OF state ON uploads
      WHEN OLD.state='processing' AND NEW.state!='processing'
      BEGIN SELECT RAISE(ABORT,'storage unavailable'); END;
    """);
    await start(original);
    final failed = await finish(state: 'failed');
    expect(failed['status'], 507);
    expect(failed['retryable'], true);
    expect(failed['received'], hasLength(1));
    expect(staged().single.path, endsWith('0.chunk'));
    expect(app.db.db.select('SELECT state FROM uploads').single['state'],
        'processing');
    app.db.db.execute('DROP TRIGGER reject_outcome');
    // Even after the disk recovers, ordinary polls or restoring a task must
    // not replay a large merge until the user actually chooses to retry.
    for (var i = 0; i < 4; i++) {
      expect(await send('GET', base), failed);
      expect(await send('PUT', base, body: metadata(original.length)), failed);
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(app.db.listBooks(), isEmpty);
    await send('POST', '$base/commit', status: 202);
    expect((await finish())['result']['fileSha256'], sha(original));
    expect(app.db.listBooks(), hasLength(1));
    expect(staged(), isEmpty);
  });

  test(
      'a lost staged preview requires a new selection instead of endless retries',
      () async {
    await seed();
    await preview(revised);
    staged().single.deleteSync();
    await restart();
    await send('POST', '$base/confirm', body: {'relation': 'new'}, status: 202);
    final failed = await finish(state: 'failed');
    expect(failed['error'], 'expired_edition');
    expect(failed['retryable'], isNot(true));
    expect(app.db.getBook(key(revised)), isNull);
    expect(staged(), isEmpty);
  });

  test(
      'blocked confirmed editions retain the exact approved options after restart',
      () async {
    await seed();
    await preview(revised);
    app.db.db.execute("""
      CREATE TEMP TRIGGER reject_edition BEFORE UPDATE OF state ON uploads
      WHEN NEW.state='completed' BEGIN SELECT RAISE(ABORT,'storage unavailable'); END;
    """);
    final options = {'relation': 'new', 'copyProgress': true};
    await send('POST', '$base/confirm', body: options, status: 202);
    final failed = await finish(state: 'failed');
    expect(failed['status'], 507);
    expect(failed['retryable'], true);
    expect(app.db.getBook(key(revised)), isNull);
    expect(staged().single.path, endsWith('edition.fb2'));
    await restart();
    expect(await send('GET', base), failed);
    await send('POST', '$base/confirm', body: {'relation': 'new'}, status: 409);
    await send('POST', '$base/confirm', body: options, status: 202);
    final done = await finish();
    expect(done['result']['lastReadPosition'], 'location');
    expect(app.db.listBooks(), hasLength(2));
    expect(staged(), isEmpty);
  });
}
