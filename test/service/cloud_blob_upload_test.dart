import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/cloud_shelf.dart';

const _part = 8 * 1024 * 1024;
const _length = 4 * _part + 17;
const _name = '漫画 100%.cbz';
const _book = 'md5:ab1234';

Future<void> _reply(HttpRequest request, Object body, [int code = 200]) async {
  request.response
    ..statusCode = code
    ..headers.contentType = ContentType.json
    ..write(jsonEncode(body));
  await request.response.close();
}

Future<void> _loseReply(HttpRequest request) async {
  final socket = await request.response.detachSocket(writeHeaders: false);
  socket.destroy();
}

// Limit tests never allocate a large file or permit a read of its contents.
class _MetadataOnlyFile implements File {
  _MetadataOnlyFile(this.bytes);
  final int bytes;

  @override
  String get path => 'book.epub';

  @override
  Future<int> length() async => bytes;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected file operation');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory temp;
  late File file;
  late String digest;
  late Map<int, String> hashes;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('anx-upload-');
    file = File('${temp.path}/$_name');
    final writer = await file.open(mode: FileMode.write);
    try {
      // Sparse data with unambiguous per-part identities and a short tail.
      for (var index = 0; index < 5; index++) {
        await writer.setPosition(index * _part);
        await writer.writeByte(index + 1);
      }
      await writer.truncate(_length);
    } finally {
      await writer.close();
    }
    digest = (await sha256.bind(file.openRead()).first).toString();
    hashes = {
      for (var index = 0; index < 5; index++)
        index: (await sha256
                .bind(file.openRead(
                    index * _part, ((index + 1) * _part).clamp(0, _length)))
                .first)
            .toString(),
    };
  });

  tearDownAll(() => temp.delete(recursive: true));

  late HttpServer server;
  late CloudSyncClient client;
  late bool current;

  CloudSyncClient connect() {
    final connection = CloudSyncClient(
      baseUrl: 'http://127.0.0.1:${server.port}',
      token: 'test-secret',
      deviceId: 'native',
      generation: 'generation-1',
      libraryId: 'test-library',
      isCurrent: () => current,
      useCertificateTrust: false,
    );
    addTearDown(connection.close);
    return connection;
  }

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    current = true;
    client = connect();
  });

  Future<Map<String, dynamic>> send({
    ProgressCallback? progress,
    CancelToken? token,
    String? key = _book,
  }) =>
      client.uploadBlob(
        sha256Hex: digest,
        file: file,
        kind: 'book',
        bookKey: key,
        onProgress: progress,
        cancelToken: token,
      );

  Map<String, Object> status(HttpRequest request, Map<int, String> parts,
          {String state = 'uploading'}) =>
      {
        'id': request.uri.pathSegments[2],
        'purpose': 'blob',
        'fileName': _name,
        'sizeBytes': _length,
        'chunkSize': _part,
        'state': state,
        'received': [
          for (final entry in parts.entries)
            {'index': entry.key, 'sha256': entry.value},
        ],
        if (state == 'completed')
          'result': {
            'sha256': digest,
            'sizeBytes': _length,
            'prevSeq': 3,
            'appliedSeq': 4,
          },
      };

  test(
      'a lost part reply and commit reply cause reads, only absent bytes retry',
      () async {
    final received = <int, String>{};
    final puts = <int, int>{};
    final progress = <int>[];
    var active = 0, peak = 0, commits = 0, queries = 0, polls = 0;
    server.listen((request) async {
      final path = request.uri.pathSegments;
      expect(path.take(2), ['api', 'uploads']);
      expect(request.headers.value('Authorization'), 'Bearer test-secret');
      expect(request.headers.value('X-Anx-Generation'), 'generation-1');
      expect(request.headers.value('X-Anx-Library'), 'test-library');
      if (path.length == 3 && request.method == 'PUT') {
        expect(jsonDecode(await utf8.decoder.bind(request).join()), {
          'purpose': 'blob',
          'fileName': _name,
          'sizeBytes': _length,
          'kind': 'book',
          'bookKey': _book,
          'sha256': digest,
        });
        return _reply(request, status(request, received));
      }
      if (path.length == 5 && path[3] == 'parts') {
        final index = int.parse(path[4]);
        final attempt = puts.update(index, (n) => n + 1, ifAbsent: () => 1);
        active++;
        if (active > peak) peak = active;
        expect(request.contentLength, index == 4 ? 17 : _part);
        expect(request.headers.value('X-Anx-Chunk-Sha256'), hashes[index]);
        expect((await sha256.bind(request).first).toString(), hashes[index]);
        await Future<void>.delayed(const Duration(milliseconds: 25));
        active--;
        if (index == 4 && attempt == 1) {
          return _reply(request, {'error': 'temporary'}, 503);
        }
        received[index] = hashes[index]!;
        if (index == 1 && attempt == 1) return _loseReply(request);
        return _reply(request, status(request, received));
      }
      await request.drain<void>();
      if (path.last == 'commit') {
        expect(received, hashes);
        expect(request.method, 'POST');
        commits++;
        return _loseReply(request);
      }
      expect(request.method, 'GET');
      queries++;
      final state = commits == 0
          ? 'uploading'
          : polls++ == 0
              ? 'processing'
              : 'completed';
      return _reply(request, status(request, received, state: state));
    });
    final result = await send(progress: (count, total) {
      expect(total, _length);
      expect(count, greaterThan(progress.lastOrNull ?? 0));
      progress.add(count);
    });
    expect(puts, {0: 1, 1: 1, 2: 1, 3: 1, 4: 2});
    expect(queries, greaterThanOrEqualTo(4));
    expect(commits, 1);
    expect(peak, inInclusiveRange(2, 3));
    expect(progress, hasLength(5));
    expect(progress.last, _length);
    expect(result['appliedSeq'], 4);
    expect(result['prevSeq'], 3);
    expect(client.bytesSent, inInclusiveRange(_length + 17, _length + 1024));
  });

  test('busy or interrupted parts check the manifest before resending',
      () async {
    final received = Map.of(hashes)..remove(4);
    final events = <String>[];
    var attempts = 0;
    server.listen((request) async {
      final path = request.uri.pathSegments;
      await request.drain<void>();
      if (path.length == 5) {
        expect(path.last, '4');
        expect(request.contentLength, 17);
        events.add('part');
        if (++attempts == 1) {
          return _reply(request, {'error': 'upload_busy'}, 429);
        }
        // A concurrent retry already made this part durable.
        received[4] = hashes[4]!;
        return _reply(request, {'error': 'upload_interrupted'}, 400);
      }
      events.add(request.method);
      final state = path.last == 'commit' ? 'completed' : 'uploading';
      return _reply(request, status(request, received, state: state));
    });
    expect((await send())['sha256'], digest);
    expect(events, ['PUT', 'part', 'GET', 'part', 'GET', 'POST']);
  });

  test('persistent upload_busy stops after three attempts and final lookup',
      () async {
    final received = Map.of(hashes)..remove(4);
    final events = <String>[];
    server.listen((request) async {
      await request.drain<void>();
      events.add(request.method);
      if (request.uri.pathSegments.length == 5) {
        return _reply(request, {'error': 'upload_busy'}, 429);
      }
      return _reply(request, status(request, received));
    });
    await expectLater(
        send(),
        throwsA(isA<DioException>()
            .having((error) => error.response?.statusCode, 'status', 429)));
    expect(events, ['PUT', 'PUT', 'GET', 'PUT', 'GET', 'PUT', 'GET']);
  });

  test('invalid input and unrelated rate limits are not upload retries',
      () async {
    final failures = [
      (400, 'invalid_size'),
      (400, 'upload_busy'),
      (429, 'rate_limited'),
      (429, 'upload_interrupted')
    ];
    var calls = 0;
    server.listen((request) async {
      await request.drain<void>();
      final (code, error) = failures[calls++];
      return _reply(request, {'error': error}, code);
    });
    for (final (code, _) in failures) {
      await expectLater(
          send(),
          throwsA(isA<DioException>()
              .having((error) => error.response?.statusCode, 'status', code)));
    }
    expect(calls, failures.length);
  });

  test('a full database keeps all parts until the next explicit commit',
      () async {
    final methods = <String>[];
    final ids = <String>{};
    var commits = 0;
    server.listen((request) async {
      await request.drain<void>();
      final path = request.uri.pathSegments;
      ids.add(path[2]);
      methods.add(request.method);
      if (path.last == 'commit') {
        return _reply(
            request,
            status(request, hashes,
                state: ++commits == 1 ? 'processing' : 'completed'));
      }
      if (commits == 0) return _reply(request, status(request, hashes));
      return _reply(request, {
        ...status(request, hashes, state: 'failed'),
        'retryable': true,
        'status': 507,
        'error': 'upload_write_failed',
      });
    });
    await expectLater(
        send(),
        throwsA(isA<DioException>()
            .having((error) => error.response?.statusCode, 'status', 507)));
    expect(methods, ['PUT', 'POST', 'GET']);
    client.close();
    client = connect();
    final progress = <int>[];
    final result = await send(progress: (count, _) => progress.add(count));
    expect(result['sha256'], digest);
    expect(progress, hasLength(hashes.length));
    expect(progress.last, _length);
    expect(methods, ['PUT', 'POST', 'GET', 'PUT', 'POST']);
    expect(ids, hasLength(1));
    expect(client.bytesSent, lessThan(1024));
  });

  test('a retryable commit requires a complete matching manifest', () async {
    final methods = <String>[];
    server.listen((request) async {
      methods.add(request.method);
      await request.drain<void>();
      final parts = Map.of(hashes);
      if (methods.length == 1) {
        parts.remove(4);
      } else {
        parts[0] = hashes[4]!;
      }
      return _reply(request, {
        ...status(request, parts, state: 'failed'),
        'retryable': true,
        'status': 507,
        'error': 'upload_write_failed',
      });
    });
    await expectLater(send(), throwsFormatException);
    await expectLater(send(), throwsFormatException);
    expect(methods, ['PUT', 'PUT']);
  });

  test('a fresh client resumes a copy without binding it, only sends the tail',
      () async {
    final received = Map.of(hashes)..remove(4);
    final ids = <String>{};
    final uploads = <int>[];
    var connected = false;
    server.listen((request) async {
      final path = request.uri.pathSegments;
      ids.add(path[2]);
      if (path.length == 3 && request.method == 'PUT') {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(body, isNot(contains('bookKey')));
        return _reply(request, status(request, received));
      }
      await request.drain<void>();
      if (path.last == 'commit') {
        expect(received, hashes);
        return _reply(request, status(request, received, state: 'completed'));
      }
      if (connected) {
        expect(path.last, '4');
        uploads.add(int.parse(path.last));
        received[4] = hashes[4]!;
        return _reply(request, status(request, received));
      }
      return _reply(request, {'error': 'offline'}, 503);
    });
    await expectLater(send(key: null), throwsA(isA<DioException>()));
    client.close();
    client = connect();
    connected = true;
    expect((await send(key: null))['sha256'], digest);
    expect(ids, hasLength(1));
    expect(uploads, [4]);
    expect(client.bytesSent, lessThan(1024));
  });

  test('a mismatched received hash stops before any data or commit', () async {
    final methods = <String>[];
    server.listen((request) async {
      methods.add(request.method);
      await request.drain<void>();
      if (request.method == 'DELETE') {
        return _reply(request, {'cancelled': true});
      }
      return _reply(request, status(request, {4: hashes[0]!}));
    });
    await expectLater(send(), throwsFormatException);
    expect(methods, ['PUT', 'DELETE']);
    expect(file.lengthSync(), _length);
  });

  test('a late response after switching libraries cannot send any parts',
      () async {
    var count = 0;
    server.listen((request) async {
      count++;
      await request.drain<void>();
      current = false;
      return _reply(request, status(request, {}));
    });
    await expectLater(send(), throwsStateError);
    expect(count, 1);
  });

  test('cancellation discards staging before committing', () async {
    final token = CancelToken();
    final paths = <String>[];
    server.listen((request) async {
      paths.add(request.method);
      await request.drain<void>();
      if (request.method == 'DELETE') {
        return _reply(request, {'cancelled': true});
      }
      return _reply(request, status(request, {4: hashes[4]!}));
    });
    await expectLater(
        send(token: token, progress: (_, __) => token.cancel()),
        throwsA(
            isA<DioException>().having(CancelToken.isCancel, 'cancel', true)));
    expect(paths, ['PUT', 'DELETE']);
  });

  test(
      'old server receives only metadata for a large book and accepts small files',
      () async {
    final paths = <String>[];
    final small = await File('${temp.path}/small.epub').writeAsString('epub');
    final smallSha = sha256.convert(utf8.encode('epub')).toString();
    server.listen((request) async {
      paths.add(request.uri.path);
      if (request.uri.path.startsWith('/api/uploads/')) {
        expect(request.contentLength, lessThan(1024));
        await request.drain<void>();
        return _reply(request, {'error': 'unknown'}, 404);
      }
      expect(request.contentLength, 4);
      expect(await utf8.decoder.bind(request).join(), 'epub');
      return _reply(request, {'sha256': smallSha, 'sizeBytes': 4});
    });
    await expectLater(send(), throwsA(isA<UnsupportedError>()));
    expect(paths, hasLength(1));
    expect(file.lengthSync(), _length);
    await client.uploadBlob(sha256Hex: smallSha, file: small, kind: 'book');
    expect(paths.last, '/api/blobs/$smallSha');
  });

  test('32 MiB and 2 GiB use metadata first, oversized inputs never start',
      () async {
    final sizes = <int>[];
    server.listen((request) async {
      expect(request.uri.path, startsWith('/api/uploads/'));
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      sizes.add(body['sizeBytes'] as int);
      return _reply(request, {'error': 'unsupported'}, 405);
    });
    Future<void> start(int size, String name) => client.uploadBlob(
        sha256Hex: digest,
        file: _MetadataOnlyFile(size),
        kind: 'book',
        fileName: name);
    for (final size in [32 << 20, 2 << 30]) {
      await expectLater(
          start(size, 'book.epub'), throwsA(isA<UnsupportedError>()));
    }
    await expectLater(
        start((32 << 20) + 1, 'source.TXT'), throwsFormatException);
    await expectLater(start((2 << 30) + 1, 'book.epub'), throwsFormatException);
    expect(sizes, [32 << 20, 2 << 30]);
  });

  test('parallel small originals and chunked copies share three request slots',
      () async {
    final small =
        await File('${temp.path}/parallel.epub').writeAsString('epub');
    final smallSha = sha256.convert(utf8.encode('epub')).toString();
    var active = 0, peak = 0;
    server.listen((request) async {
      active++;
      if (active > peak) peak = active;
      await request.drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      active--;
      return request.uri.path.startsWith('/api/uploads/')
          ? _reply(request, {'error': 'unsupported'}, 405)
          : _reply(request, {'sha256': smallSha, 'sizeBytes': 4});
    });
    await Future.wait([
      for (var index = 0; index < 3; index++) ...[
        expectLater(send(key: 'book-$index'), throwsA(isA<UnsupportedError>())),
        client.uploadBlob(sha256Hex: smallSha, file: small, kind: 'book'),
      ],
    ]);
    expect(peak, 3);
  });

  test('failed edition check preserves the queue conflict and original',
      () async {
    final methods = <String>[];
    server.listen((request) async {
      methods.add(request.method);
      await request.drain<void>();
      if (request.method == 'DELETE') {
        return _reply(request, {'cancelled': true});
      }
      return _reply(request, {
        ...status(request, hashes, state: 'failed'),
        'error': 'wrong_edition',
        'status': 409,
      });
    });
    await expectLater(
        send(),
        throwsA(isA<DioException>().having(
            SyncFailure.classify, 'queue result', SyncFailure.conflict)));
    expect(methods, ['PUT', 'DELETE']);
    expect(file.lengthSync(), _length);
  });

  test('a stale completed receipt requires current binding and digest',
      () async {
    final methods = <String>[];
    server.listen((request) async {
      methods.add(request.method);
      if (request.uri.path == '/api/blobs/check') {
        expect(jsonDecode(await utf8.decoder.bind(request).join()),
            {'verifyBook': _book, 'sha256': digest});
        return _reply(request, {'verified': true});
      }
      await request.drain<void>();
      return _reply(request, {
        ...status(request, hashes, state: 'completed'),
        'result': {'sha256': 'b' * 64, 'sizeBytes': _length},
      });
    });
    await expectLater(send(), throwsFormatException);
    expect(methods, ['PUT', 'POST']);
  });

  test('revocation and restoration errors stay distinct from a network retry',
      () async {
    var count = 0;
    server.listen((request) async {
      await request.drain<void>();
      count++;
      return _reply(
          request, {'error': 'library_changed'}, count == 1 ? 401 : 409);
    });
    for (var n = 0; n < 2; n++) {
      await expectLater(send(), throwsA(isA<CloudAuthRevokedException>()));
    }
    expect(count, 2);
  });

  test(
      'a failed sync resumes through confirmed repair before releasing the local copy',
      () async {
    final (container, meter, device, peer) =
        await openCloudShelf(platform: 'windows');
    Prefs().autoSync = false;
    Prefs().syncComicFiles = true;
    final sync = container.read(syncProvider.notifier);
    sync.stopEventStream();
    final db = await DBHelper().database;
    final now = DateTime.now().toUtc().toIso8601String();
    final original = await file.copy(getBasePath('file/$_name'));
    final edition = (await md5.bind(original.openRead()).first).toString();
    final id = await db.insert('tb_books', {
      'title': _name,
      'cover_path': '',
      'file_path': 'file/$_name',
      'last_read_position': 'page-1',
      'reading_percentage': 0.1,
      'author': 'Anx',
      'is_deleted': 0,
      'description': '',
      'rating': 0.0,
      'group_id': 0,
      'file_md5': edition,
      'create_time': now,
      'update_time': now,
    });
    meter.beforeRequest = (path) async {
      if (path.endsWith('/parts/4')) meter.abortNextRequest = true;
    };
    await sync.syncData(SyncDirection.both, null, trigger: SyncTrigger.manual);
    await sync.waitUntilSyncQueueIdleForTesting();
    final report = (await container.read(syncV2ReportProvider.future))!;
    expect(report.failedFiles, contains(_name), reason: sync.lastSyncError);
    expect(await original.exists(), isTrue);
    expect((await peer.listBooks()).single.blob.hasFile, isFalse);
    final book = await bookDao.selectBookById(id);
    meter.reset();
    meter.beforeRequest = (path) async {
      if (path.endsWith('/commit')) meter.dropNextReply = true;
    };
    var confirmed = 0;
    await sync.releaseBook(book, confirmUpload: (bytes, url) async {
      confirmed++;
      expect(bytes, _length);
      expect(url, device.baseUrl);
      return true;
    });
    expect(confirmed, 1);
    expect(await original.exists(), isFalse, reason: meter.requests.join(", "));
    expect(
        meter.requests
            .where((r) => r.contains('/parts/'))
            .map((r) => r.split('/').last),
        ['4']);
    expect(meter.requests.where((r) => r.endsWith('/commit')), hasLength(1));
    expect((await peer.listBooks()).single.blob.fileSha256, digest);
    expect(await peer.verifyBookCopy('md5:$edition', digest), isTrue);
    expect(await sync.downloadBook(book), isTrue);
    expect((await sha256.bind(original.openRead()).first).toString(), digest);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
