import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/server.dart';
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
    for (var n = 0; n < 1000; n++) {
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
    final resumed = await send('PUT', base, body: meta);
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
      metadata(2 << 30),
      {...metadata(32 << 20), 'fileName': 'legal.TXT'},
    ]) {
      await send('PUT', base, body: m, status: 201);
      expect(staged(), isEmpty);
      await send('DELETE', base);
    }
    for (final m in [
      metadata((2 << 30) + 1),
      {...metadata((32 << 20) + 1), 'fileName': 'too.TXT'}
    ]) {
      await send('PUT', base, body: m, status: 413);
    }
    for (final m in [
      metadata(0),
      metadata(-1),
      metadata(3, purpose: 'blob'),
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
    await part(0, [...original, 0], status: 413);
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
    expect(staged(), hasLength(1));
    final replacement = await app.auth.issueDeviceToken(
        requestedDeviceId: device,
        deviceName: 'replacement',
        platform: 'windows');
    await send('GET', base, status: 401);
    headers['authorization'] = 'Bearer ${replacement.token}';
    await send('GET', base, status: 404);
    expect(staged(), isEmpty);
    await send('PUT', base, body: metadata(original.length));
    await part(0, original);
    app.db.setMeta('generation', 'new-generation');
    headers['x-anx-generation'] = 'new-generation';
    await send('GET', base, status: 404);
    await restart();
    expect(staged(), isEmpty);
    expect(app.db.listBooks(), isEmpty);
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
