import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/import/book_importer.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/routes/upload_body.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

// Hold the destination check open to reproduce two writers both seeing a
// missing file, without depending on the host's scheduling or rename rules.
final class _DeliveryProbe extends IOOverrides {
  _DeliveryProbe(this.contentPath);
  final String contentPath;
  final entered = Completer<void>();
  final resume = Completer<void>();
  int checks = 0;

  @override
  File createFile(String path) {
    final real = super.createFile(path);
    return path == contentPath ? _Destination(real, this) : real;
  }
}

class _Destination implements File {
  _Destination(this.file, this.probe);
  final File file;
  final _DeliveryProbe probe;
  @override
  String get path => file.path;
  @override
  Directory get parent => file.parent;
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      file.open(mode: mode);
  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      file.openRead(start, end);
  @override
  Future<bool> exists() async {
    final result = await file.exists();
    if (++probe.checks == 1) {
      probe.entered.complete();
      await probe.resume.future;
    }
    return result;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory root;
  late AnxCloudApp app;
  late HttpServer server;
  late Map<String, String> headers;
  Uri url(String route) =>
      Uri.parse('http://127.0.0.1:${server.port}/api/$route');
  List<File> tmp() =>
      Directory(app.blobStore.tmpRoot).listSync().whereType<File>().toList();
  List<File> blobs() => Directory(app.blobStore.blobsRoot)
      .listSync(recursive: true)
      .whereType<File>()
      .toList();
  void clean() {
    expect(tmp(), isEmpty);
    expect(blobs(), isEmpty);
    expect(app.db.listBooks(), isEmpty);
    expect(app.db.db.select('SELECT * FROM blobs'), isEmpty);
  }

  Future<void> waitFor(bool Function() check) async {
    for (var i = 0; i < 200; i++) {
      if (check()) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(check(), isTrue);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('book-upload-');
    app = AnxCloudApp(dataDir: root.path);
    final device =
        await app.auth.issueDeviceToken(deviceName: 'Upload', platform: 'web');
    headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'x-filename': 'sample.fb2',
    };
    server = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
  });
  tearDown(() async {
    await server.close(force: true);
    await app.close();
    await root.delete(recursive: true);
  });

  final payload = utf8.encode('<FictionBook><body>蓝色海岸</body></FictionBook>');
  final sha = sha256.convert(payload).toString();
  final blob = 'blobs/$sha?kind=book';

  test('CLI source and byte imports apply the same probes and preserve input',
      () async {
    final importer = BookImporter(app.db, app.blobStore, app.comics);
    final file = File('${root.path}/Bad.mObI')..writeAsBytesSync(payload);
    await expectLater(
        importer.add(
            fileName: 'Bad.MOBI', source: file, device: 'cli', hardlink: true),
        throwsFormatException);
    expect(await file.readAsBytes(), payload);
    clean();
    await expectLater(
        importer.add(fileName: 'Bad.PDF', bytes: payload, device: 'cli'),
        throwsFormatException);
    clean();
    final bytes = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile('body.fB2', payload.length, payload)));
    final zip = File('${root.path}/Coast.FB2.Zip')..writeAsBytesSync(bytes);
    final first = await importer.add(
        fileName: 'Coast.FB2.Zip', source: zip, device: 'cli', hardlink: true);
    expect(first.book.record.title, 'Coast');
    expect(first.book.record.filePath, endsWith('.fb2.zip'));
    final again = await importer.add(
        fileName: 'same.fb2.zip',
        bytes: Uint8List.fromList(bytes),
        device: 'cli');
    expect(again.added, isFalse);
    expect(again.book.record.bookKey, first.book.record.bookKey);
    expect(await zip.readAsBytes(), bytes);
    expect(await blobs().single.readAsBytes(), bytes);
    expect(tmp(), isEmpty);
  });

  test('replacement scope matches the portable JSON book key', () async {
    final imported =
        await http.post(url('books/import'), headers: headers, body: payload);
    expect(imported.statusCode, 201);
    final key = app.db.listBooks().single.record.bookKey;
    final expected = sha256.convert(utf8.encode(jsonEncode(key))).toString();
    Future<Map> get(String path) async =>
        jsonDecode((await http.get(url(path), headers: headers)).body);
    final detail = await get('books/${Uri.encodeComponent(key)}');
    expect(detail['replacementScope'], expected);
    final list = await get('books?replacementScopes=1');
    expect(list['books'].single['replacementScope'], expected);
    expect((await get('books'))['books'].single['replacementScope'], isNull);
  });

  test('oversized length declarations differ from damaged file content',
      () async {
    for (final size in ['9007199254740992', '999999999999999999999999']) {
      final response = await http.post(url('books/import'),
          headers: {...headers, 'x-anx-file-size': size}, body: payload);
      expect(response.statusCode, 413);
      expect(jsonDecode(response.body)['error'], 'upload_size_unrepresentable');
    }
    clean();
  });

  test('wrong book formats leave no originals', () async {
    final unknown = Uint8List(144)
      ..setAll(60, ascii.encode('BOOKMOBI'))
      ..setAll(112, ascii.encode('MOBI'));
    ByteData.sublistView(unknown)
      ..setUint16(76, 2)
      ..setUint32(78, 96)
      ..setUint32(86, 128)
      ..setUint16(96, 1234);
    for (final (name, bytes) in [
      ('invalid.EpUb', payload),
      ('invalid.md', [...utf8.encode('# 标题\n'), 0xff]),
      ('binary.markdown', [65, 0, 66]),
      ('empty.MD', utf8.encode('\uFEFF \r\n ')),
      ('invalid.PDF', payload),
      ('invalid.Cbz', payload),
      ('invalid.mobi', payload),
      ('unsupported.AzW3', unknown),
      ('invalid.FB2', utf8.encode('<html><body>test</body></html>')),
      ('no-body.fb2', utf8.encode('<FictionBook/>')),
      ('truncated.fb2', utf8.encode('<FictionBook><body>')),
      ('bad.fb2.ZIP', payload),
      (
        'bad.FB2.zip',
        ZipEncoder().encode(Archive()
          ..addFile(ArchiveFile('inner.Fb2', 4, ascii.encode('text'))))
      ),
    ]) {
      final result = await http.post(url('books/import'),
          headers: {...headers, 'x-filename': name}, body: bytes);
      expect(result.statusCode, 400, reason: name);
      expect(jsonDecode(result.body)['error'], 'invalid_book');
      clean();
    }
  });

  test('FB2 validates malformed content even beyond former partial probes',
      () async {
    final file = File(p.join(root.path, 'large.fb2'));
    final sink = await file.open(mode: FileMode.write);
    try {
      await sink.writeString('<FictionBook><body>');
      await sink.truncate((128 << 20) + 1);
    } finally {
      await sink.close();
    }
    await expectLater(
        BookImporter.validateDocument(file, '.fb2'), throwsFormatException);
  });

  test('PDF with leading whitespace can be saved without a working cover',
      () async {
    final bytes = ascii.encode('  \t\n%PDF-1.6\n%Partially damaged fixture');
    final result = await http.post(url('books/import'),
        headers: {...headers, 'x-filename': 'Leading.PDF'}, body: bytes);
    expect(result.statusCode, 201);
    expect(await blobs().single.readAsBytes(), bytes);
  });

  test('legacy FB2 ZIP with a single XML file uses the reader fallback',
      () async {
    final bytes = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile('only.xml', payload.length, payload)));
    final result = await http.post(url('books/import'),
        headers: {...headers, 'x-filename': 'Coast.FB2.ZIP'}, body: bytes);
    expect(result.statusCode, 201);
    expect(jsonDecode(result.body)['title'], 'Coast');
    expect(await blobs().single.readAsBytes(), bytes);
  });

  test(
      'empty native original must not be published even with a matching digest',
      () async {
    final r = await http.put(url('blobs/${sha256.convert([])}?kind=book'),
        headers: headers, body: Uint8List(0));
    expect(r.statusCode, 400);
    clean();
  });

  test(
      'declared body or file size is checked before import and before promotion',
      () async {
    for (final route in ['books/import', blob, 'assets/font']) {
      final method = route == blob ? 'PUT' : 'POST';
      for (final size in [
        0,
        payload.length - 1,
        payload.length + 1,
        (2 << 30) + 1
      ]) {
        final r = await app.buildHandler()(Request(method, url(route),
            headers: {...headers, 'content-length': '$size'},
            body: Stream.value(payload)));
        expect(r.statusCode, 400, reason: '$route declared $size');
        clean();
      }
    }
    final r = await http.post(url('books/import'),
        headers: {...headers, 'x-anx-file-size': '${payload.length + 1}'},
        body: payload);
    expect(r.statusCode, 400);
    clean();
  });

  const partHeader =
      '--test\r\nContent-Disposition: form-data; name="book"; filename="sample.fb2"\r\n\r\n';
  const afterFile =
      '\r\n--test\r\nContent-Disposition: form-data; name="title"\r\n\r\nmore';
  const end = '\r\n--test--\r\n';
  test('multipart file stays private until the complete request is accepted',
      () async {
    final request = http.StreamedRequest('POST', url('books/import'))
      ..headers.addAll(
          {...headers, 'content-type': 'multipart/form-data; boundary=test'});
    final future = request.send();
    request.sink.add(
        [...utf8.encode(partHeader), ...payload, ...utf8.encode(afterFile)]);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final visible = app.db.listBooks().length;
    request.sink.add(utf8.encode(end));
    await request.sink.close();
    final result = await http.Response.fromStream(await future);
    expect(result.statusCode, 201);
    expect(visible, 0);
    expect(jsonDecode(result.body)['fileSha256'], sha);
    expect(tmp(), isEmpty);
  });
  test(
      'incomplete multipart rejects both partial file and partial trailing metadata',
      () async {
    for (final suffix in ['', afterFile, '\r\n--test-', '\r\n--test--junk']) {
      final body = [
        ...utf8.encode(partHeader),
        ...payload,
        ...utf8.encode(suffix)
      ];
      final r = await http
          .post(url('books/import'),
              headers: {
                ...headers,
                'content-type': 'multipart/form-data; boundary=test'
              },
              body: body)
          .timeout(const Duration(seconds: 3));
      expect(r.statusCode, 400);
      clean();
    }
  });
  test('empty book, wrong digest, and malformed names leave nothing registered',
      () async {
    expect(
        (await http.post(url('books/import'),
                headers: headers, body: Uint8List(0)))
            .statusCode,
        400);
    expect(
        (await http.put(url(blob), headers: headers, body: payload.sublist(1)))
            .statusCode,
        400);
    expect(
        (await http.post(url('books/import'),
                headers: {...headers, 'x-filename': 'sample%xx.fb2'},
                body: payload))
            .statusCode,
        400);
    clean();
  });
  test(
      'actual disconnect midway with Content-Length or chunked leaves no state',
      () async {
    for (final route in ['books/import', blob, 'assets/font']) {
      final method = route == blob ? 'PUT' : 'POST';
      for (final chunked in [false, true]) {
        final socket = await Socket.connect('127.0.0.1', server.port);
        const length = 1 << 19;
        try {
          socket.write(
              '$method /api/$route HTTP/1.1\r\nHost: 127.0.0.1:${server.port}\r\n');
          headers.forEach((key, value) => socket.write('$key: $value\r\n'));
          socket.write(chunked
              ? 'Transfer-Encoding: chunked\r\n\r\n80000\r\n'
              : 'Content-Length: 10000000\r\n\r\n');
          socket.add(Uint8List(length));
          if (chunked) socket.write('\r\n');
          await socket.flush();
          await waitFor(() => tmp().any((f) => f.lengthSync() > 0));
        } finally {
          socket.destroy();
        }
        await waitFor(() => tmp().isEmpty);
        clean();
      }
    }
    final result =
        await http.post(url('books/import'), headers: headers, body: payload);
    expect(result.statusCode, 201);
    expect(jsonDecode(result.body)['fileSha256'], sha);
    expect(tmp(), isEmpty);
  });

  test('write interruption and destination failure allow clean retry',
      () async {
    Stream<List<int>> truncated() async* {
      yield payload;
      await tmp().single.writeAsBytes([]);
    }

    final result = await app.buildHandler()(Request('POST', url('books/import'),
        headers: headers, body: truncated()));
    expect(result.statusCode, 507);
    clean();
    final block = File('${app.blobStore.blobsRoot}/book')
      ..writeAsStringSync('occupied');
    final failed = await http.put(url(blob), headers: headers, body: payload);
    expect(failed.statusCode, 507);
    await block.delete();
    clean();
    final retry = await http.put(url(blob), headers: headers, body: payload);
    expect(retry.statusCode, 201);
    expect(await blobs().single.readAsBytes(), payload);
    expect(tmp(), isEmpty);
  });

  test('only one writer checks a blob at a time, other books stay independent',
      () async {
    final store = app.blobStore;
    final path =
        p.join(store.blobsRoot, 'book', sha.substring(0, 2), '$sha.fb2');
    final probe = _DeliveryProbe(path);
    final input = File(p.join(root.path, 'input.fb2'))
      ..writeAsBytesSync(payload);
    await IOOverrides.runWithIOOverrides(() async {
      final first = store.putStream(Stream.value(payload),
          kind: 'book', originalFileName: 'a.fb2');
      await probe.entered.future;
      final again = store.ingestLocalFile(input, kind: 'book');
      final ready = Completer<void>();
      final third = store.putStream(Stream.value(payload),
          kind: 'book',
          originalFileName: 'b.fb2',
          beforePromote: (_, __) => ready.complete());
      await ready.future;
      try {
        // A write to a different target must finish while the first
        // destination check is outstanding.
        final other = await store.putBytes(Uint8List(128 << 10),
            kind: 'book', originalFileName: 'z.fb2');
        expect(other.sha256, isNot(sha));
        expect(probe.checks, 1);
      } finally {
        probe.resume.complete();
        final all = await Future.wait([first, again, third]);
        expect(all.map((b) => b.sha256), everyElement(sha));
      }
    }, probe);
    expect(await File(path).readAsBytes(), payload);
    expect(blobs(), hasLength(2));
    expect(tmp(), isEmpty);
  });

  test('simultaneous raw imports and interrupted original download can retry',
      () async {
    final bytes = Uint8List(4 << 20)
      ..fillRange(0, 4 << 20, 32)
      ..setRange((4 << 20) - payload.length, 4 << 20, payload);
    final results = await Future.wait(List.generate(3,
        (_) => http.post(url('books/import'), headers: headers, body: bytes)));
    expect(results.map((r) => r.statusCode), unorderedEquals([201, 200, 200]));
    expect(app.db.listBooks(), hasLength(1));
    expect(blobs(), hasLength(1));
    final key = jsonDecode(results.first.body)['bookKey'];
    final original = url('books/$key/original');
    final client = HttpClient();
    try {
      final request = await client.getUrl(original);
      headers.forEach(request.headers.set);
      final response = await request.close();
      expect(response.statusCode, 200);
      expect((await response.first).length, lessThan(bytes.length));
    } finally {
      client.close(force: true);
    }
    final range = await http.get(original,
        headers: {...headers, 'range': 'bytes=-${payload.length}'});
    expect(range.statusCode, 206);
    expect(range.bodyBytes, payload);
    final seq = app.db.latestSeq;
    final retry =
        await http.post(url('books/import'), headers: headers, body: bytes);
    expect(retry.statusCode, 200);
    expect(jsonDecode(retry.body)['alreadyExists'], true);
    expect(app.db.latestSeq, seq);
    expect(tmp(), isEmpty);
  });
  test(
      'resending a missing TXT source preserves its converted book and original name',
      () async {
    final source = utf8.encode('第一章 海面\n蓝色海岸。\n');
    Future<http.Response> send(String name) => http.post(url('books/import'),
        headers: {...headers, 'x-filename': name}, body: source);
    expect((await send('sea.txt')).statusCode, 201);
    final old = app.db.listBooks().single;
    final original = url('books/${old.record.bookKey}/original');
    await blobs().singleWhere((f) => f.path.endsWith('.txt')).delete();
    expect((await http.get(original, headers: headers)).statusCode, 404);
    final response = await send('repeated.txt');
    final download = await http.get(original, headers: headers);
    expect(download.statusCode, 200);
    expect(download.bodyBytes, source);
    expect(download.headers['content-disposition'], contains('sea.txt'));
    expect(jsonDecode(response.body)['repaired'], true);
    expect((await send('again.txt')).statusCode, 200);
    final raw = blobs().singleWhere((f) => f.path.endsWith('.txt'));
    await raw.writeAsBytes(List.filled(source.length, 32));
    expect((await send('again.txt')).statusCode, 201);
    expect(await raw.readAsBytes(), source);
    // Failing to persist a receipt must reach the caller even when the file
    // itself was successfully recovered. Never report a fabricated receipt.
    await raw.delete();
    final importer = BookImporter(app.db, app.blobStore, app.comics);
    await expectLater(
        importer.add(
            fileName: 'again.txt',
            bytes: Uint8List.fromList(source),
            device: 'cli',
            onCommitted: (_, __, repaired) {
              expect(repaired, isTrue);
              throw StateError('receipt write failed');
            }),
        throwsStateError);
    expect(await raw.readAsBytes(), source);
    expect(app.db.listBooks().single.fileSha256, old.fileSha256);
    expect(app.db.listBooks().single.serverSeq, old.serverSeq);
    expect(blobs().where((f) => f.path.endsWith('.epub')), hasLength(1));
    expect(tmp(), isEmpty);
  });

  test('simultaneous texts keep only one original and one converted book',
      () async {
    final source = utf8.encode('第一章 海面\n蓝色海岸。\n' * 500);
    final results = await Future.wait(List.generate(
        3,
        (_) => http.post(url('books/import'),
            headers: {...headers, 'x-filename': 'sea.txt'}, body: source)));
    expect(results.map((r) => r.statusCode), unorderedEquals([201, 200, 200]));
    expect(app.db.listBooks(), hasLength(1));
    expect(blobs().where((f) => f.path.endsWith('.epub')), hasLength(1));
    expect(blobs().where((f) => f.path.endsWith('.txt')), hasLength(1));
    expect(Directory(app.blobStore.tmpRoot).listSync(), isEmpty);
    final key = jsonDecode(results.first.body)['bookKey'];
    expect(
        (await http.get(url('books/$key/original'), headers: headers))
            .bodyBytes,
        source);
    final converted = await blobs()
        .singleWhere((f) => f.path.endsWith('.epub'))
        .readAsBytes();
    final digest = sha256.convert(converted);
    final native = await http.put(url('blobs/$digest?kind=book&bookKey=$key'),
        headers: {...headers, 'x-filename': 'sea.epub'}, body: converted);
    expect(native.statusCode, 201);
    expect(blobs().where((f) => f.path.endsWith('.epub')), hasLength(1));
  });

  test('server bounds streamed request sizes even without Content-Length',
      () async {
    final block = Uint8List(1 << 20);
    final near = List<List<int>>.filled(2048, block);
    await checkedUpload(Stream.fromIterable(near), limit: maxUploadBytes)
        .drain<void>();
    await expectLater(
        checkedUpload(
                Stream.fromIterable([
                  ...near,
                  [1]
                ]),
                limit: 2 << 30)
            .drain<void>(),
        throwsA(isA<UploadFailure>().having((e) => e.status, 'status', 413)));
    clean();
  });
  test(
      'startup cleans abandoned converter and blob scratch, not unrelated data',
      () async {
    final tmpRoot = Directory(app.blobStore.tmpRoot);
    final conversions = [
      tmpRoot.createTempSync('anx-convert-'),
      Directory(p.join(tmpRoot.path, 'anx-convert-aBC123'))..createSync(),
      Directory(p.join(tmpRoot.path, 'anx-convert-2f980891'))..createSync(),
    ];
    for (final conversion in conversions) {
      File(p.join(conversion.path, 'part')).writeAsStringSync('unfinished');
      File('${conversion.path}.epub').writeAsStringSync('unfinished');
    }
    File(p.join(tmpRoot.path, '.blob-lost.part'))
        .writeAsStringSync('unfinished');
    final unrelated = [
      for (final name in [
        'unrelated',
        'anx-convert-2f980891.epub.bak',
        'anx-convert-nothexzz.epub'
      ])
        File(p.join(tmpRoot.path, name))..writeAsStringSync('keep')
    ];
    final otherDir = Directory(p.join(tmpRoot.path, 'anx-convert-2f980891-old'))
      ..createSync();
    final nested = File(p.join(otherDir.path, 'part'))
      ..writeAsStringSync('keep');
    app.blobStore.cleanupOrphanTempFiles();
    expect(
        tmpRoot.listSync().map((f) => f.path),
        unorderedEquals(
            [...unrelated.map((file) => file.path), otherDir.path]));
    for (final file in [...unrelated, nested]) {
      expect(file.readAsStringSync(), 'keep');
    }
  });

  test(
      'multipart handles split delimiters, binary bytes and a late metadata failure',
      () async {
    final bytes = ZipEncoder().encode(Archive()
      ..addFile(ArchiveFile('body.FB2', payload.length, payload))
      ..addFile(ArchiveFile.noCompress(
          'bytes.bin', 256, Uint8List.fromList(List.generate(256, (i) => i)))));
    final multipartHeaders = {
      ...headers,
      'content-type': 'multipart/form-data; boundary="test"',
      'x-anx-file-size': bytes.length.toString()
    };
    final body = [
      ...utf8.encode(partHeader.replaceAll('sample.fb2', '蓝色;100%.fB2.Zip')),
      ...bytes,
      ...utf8.encode(afterFile)
    ];
    final gate = Completer<void>();
    Stream<List<int>> delayed() async* {
      yield body;
      await gate.future;
      throw const HttpException('metadata interrupted');
    }

    final result = app.buildHandler()(Request('POST', url('books/import'),
        headers: multipartHeaders, body: delayed()));
    try {
      await waitFor(() => tmp().any((f) => f.lengthSync() == bytes.length));
      expect(app.db.listBooks(), isEmpty);
      expect(blobs(), isEmpty);
    } finally {
      gate.complete();
    }
    expect((await result).statusCode, 400);
    clean();
    final whole = [...body, ...utf8.encode(end)];
    final success = await app.buildHandler()(Request(
        'POST', url('books/import'),
        headers: multipartHeaders,
        body: Stream.fromIterable(whole.map((b) => [b]))));
    expect(success.statusCode, 201);
    expect(await blobs().single.readAsBytes(), bytes);
    expect(tmp(), isEmpty);
  });

  test('a broken TXT conversion does not hold a later upload in the queue',
      () async {
    final h = {...headers, 'x-filename': 'a.TXT'};
    final invalid =
        await http.post(url('books/import'), headers: h, body: Uint8List(400));
    expect(invalid.statusCode, 400);
    clean();
    final retry = await http.post(url('books/import'),
        headers: h, body: utf8.encode('蓝色的海岸'));
    expect(retry.statusCode, 201);
    expect(Directory(app.blobStore.tmpRoot).listSync(), isEmpty);
  });

  if (Platform.environment['ANX_UPLOAD_TEXT_LIMIT'] == '1') {
    test('32 MiB TXT still preserves the exact original bytes', () async {
      final h = {...headers, 'x-filename': 'large.TXT'};
      const length = 32 << 20;
      final data = Uint8List(length)..fillRange(0, length, 97);
      for (int i = 8191; i < length; i += 8192) {
        data[i] = 10;
      }
      final before = ProcessInfo.currentRss;
      var peak = before;
      final timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        final now = ProcessInfo.currentRss;
        if (now > peak) peak = now;
      });
      final sw = Stopwatch()..start();
      try {
        final response =
            await http.post(url('books/import'), headers: h, body: data);
        expect(response.statusCode, 201, reason: response.body);
        final key = jsonDecode(response.body)['bookKey'];
        expect(key, 'md5:${md5.convert(data)}');
        final raw =
            await http.get(url('books/$key/original'), headers: headers);
        expect(sha256.convert(raw.bodyBytes), sha256.convert(data));
        expect(Directory(app.blobStore.tmpRoot).listSync(), isEmpty);
        print(
            '32MiB elapsed=${sw.elapsedMilliseconds}ms combined test client and server RSS before=$before peak=$peak');
      } finally {
        timer.cancel();
      }
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
  test(
      'native stale or wrong-edition uploads do not leave unregistered originals',
      () async {
    final missing = await http.put(url('$blob&bookKey=md5:missing'),
        headers: headers, body: payload);
    expect(missing.statusCode, 409);
    clean();
    final source =
        await http.post(url('books/import'), headers: headers, body: payload);
    final key = jsonDecode(source.body)['bookKey'];
    final different = utf8.encode('different file');
    final digest = sha256.convert(different);
    for (final kind in ['book', 'cover']) {
      final result = await http.put(
          url('blobs/$digest?kind=$kind&bookKey=$key'),
          headers: headers,
          body: different);
      expect(result.statusCode, 409);
      expect(tmp(), isEmpty);
      expect(blobs(), hasLength(1));
      expect(app.db.getBlobBySha256(digest.toString()), isNull);
    }
    final retry = await http.put(url('$blob&bookKey=$key'),
        headers: headers, body: payload);
    expect(retry.statusCode, 201);
    expect(blobs(), hasLength(1));
  });
}
