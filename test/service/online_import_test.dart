import 'dart:io';

import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../integration_test/pdf_fixture.dart';
import '../../server/test/large_epub_fixture.dart';
import '../support/cloud_test_server.dart';
import '../support/cloud_wire_meter.dart';

Future<File> _epub(Directory root, String fileName, String prefix) async {
  final result = await Process.run(
      'node',
      [
        '--input-type=module',
        '-e',
        "import {makeEpub} from './scripts/cloud_browser_epub_fixture.mjs'; process.stdout.write(makeEpub('$prefix'));",
      ],
      stdoutEncoding: null);
  if (result.exitCode != 0) {
    throw StateError('Could not generate synthetic EPUB: ${result.stderr}');
  }
  final file = File('${root.path}/$fileName');
  await file.parent.create(recursive: true);
  return file.writeAsBytes(result.stdout as List<int>);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory root;
  late Process server;
  late String origin;
  late CloudWireMeter wire;
  late CloudSyncClient client;
  late String token, deviceId, generation, libraryId;
  var clientReady = false;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('anx-online-import-');
    final started = await startCloudTestServer(root, 'cloud');
    server = started.$1;
    wire = await CloudWireMeter.open(started.$2);
    origin = wire.url;
    final login = await CloudSyncClient.loginDevice(
      url: origin,
      password: cloudTestPassword,
      deviceId: 'online-import-test'.padRight(36, '1'),
      deviceName: 'online-import-test',
      platform: 'android',
      useCertificateTrust: false,
    );
    token = login.token;
    deviceId = login.deviceId;
    generation = login.generation;
    libraryId = login.libraryId;
    client = CloudSyncClient(
      baseUrl: origin,
      token: token,
      deviceId: deviceId,
      generation: generation,
      libraryId: libraryId,
      useCertificateTrust: false,
    );
    clientReady = true;
  });

  tearDownAll(() async {
    if (clientReady) client.close();
    await wire.close();
    await stopCloudTestServer(server);
    await root.delete(recursive: true);
  });

  test('EPUB, CBZ and PDF return their actual server book keys', () async {
    final epub = await _epub(root, 'harbor.epub', 'Harbor');
    final image = await File('assets/images/bgimg/bg1.jpg').readAsBytes();
    final comicArchive = Archive()
      ..addFile(ArchiveFile('page1.jpg', image.length, image))
      ..addFile(ArchiveFile('page2.jpg', image.length, image));
    final cbz = await File('${root.path}/gallery.cbz')
        .writeAsBytes(ZipEncoder().encodeBytes(comicArchive));
    final pdf = await File('${root.path}/atlas.pdf')
        .writeAsBytes(buildThreePageTestPdf());

    for (final (file, format) in [
      (epub, 'epub'),
      (cbz, 'cbz'),
      (pdf, 'pdf'),
    ]) {
      final result = await client.importBook(file);
      expect(result['bookKey'], isA<String>());
      expect((result['bookKey'] as String), isNotEmpty);
      expect(result['format'], format);
      expect(result, isNot(contains('alreadyExists')));
      expect(result, isNot(contains('repaired')));
    }
  });

  test('same file returns alreadyExists with the original book key', () async {
    final file = await _epub(root, 'repeat.epub', 'Repeat');
    final first = await client.importBook(file);
    final second = await client.importBook(file);
    expect(second['bookKey'], first['bookKey']);
    expect(second['alreadyExists'], isTrue);
    expect(second['repaired'], isNot(true));

    final db = sqlite3.open('${root.path}/cloud/db/anx_cloud.db');
    try {
      db.execute('UPDATE books SET file_sha256=NULL WHERE book_key=?',
          [first['bookKey']]);
      expect(
          db.select('SELECT file_sha256 FROM books WHERE book_key=?',
              [first['bookKey']]).single['file_sha256'],
          isNull);
    } finally {
      db.dispose();
    }
    final repaired = await client.importBook(file);
    expect(repaired['bookKey'], first['bookKey']);
    expect(repaired['repaired'], isTrue);
    expect(repaired['alreadyExists'], isNot(true));
  });

  test('same filename with changed contents does not overwrite the old book',
      () async {
    final oldFile = await _epub(root, 'old/same-name.epub', 'OldContent');
    final newFile = await _epub(root, 'new/same-name.epub', 'NewContent');
    final oldBook = await client.importBook(oldFile);
    final newBook = await client.importBook(newFile);
    expect(newBook['bookKey'], isNot(oldBook['bookKey']));
    expect(newBook['alreadyExists'], isNot(true));
    expect(newBook['repaired'], isNot(true));
    final oldRecord = await client.lookupBook(oldBook['bookKey'] as String);
    expect(oldRecord?.record.bookKey, oldBook['bookKey']);
    expect(oldRecord?.record.filePath, startsWith('file/'));
    expect(oldRecord?.blob.fileSha256, isNot(newBook['fileSha256']));
  });

  test('large EPUB is chunked and reports monotonic transfer progress',
      () async {
    final file = File('${root.path}/large.epub');
    writeLargeEpub(file, imageMiB: 33);
    final length = await file.length();
    expect(length, greaterThan(32 * 1024 * 1024));
    final progress = <int>[];
    final result = await client.importBook(file, onProgress: (sent, total) {
      expect(total, length);
      expect(sent, greaterThan(progress.isEmpty ? 0 : progress.last));
      progress.add(sent);
    });
    expect(result['bookKey'], isA<String>());
    expect(progress, hasLength(5));
    expect(progress.last, length);
    expect(wire.requests.where((r) => r.contains('/parts/')), isNotEmpty);
  });

  test('lost commit response is reconciled by status read, not reposted',
      () async {
    final file = await _epub(root, 'lost-ack.epub', 'LostAck');
    final commitsBefore =
        wire.requests.where((r) => r.endsWith('/commit')).length;
    final readsBefore =
        wire.requests.where((r) => r.startsWith('GET /api/uploads/')).length;
    wire.beforeRequest = (path) async {
      if (path.endsWith('/commit')) wire.dropNextReply = true;
    };
    final result = await client.importBook(file);
    wire.beforeRequest = null;
    expect(result['bookKey'], isA<String>());
    final commitsAfter =
        wire.requests.where((r) => r.endsWith('/commit')).length;
    final readsAfter =
        wire.requests.where((r) => r.startsWith('GET /api/uploads/')).length;
    expect(commitsAfter - commitsBefore, 1);
    expect(readsAfter, greaterThan(readsBefore));
  });

  test('interrupted transfer leaves resumable progress for an explicit retry',
      () async {
    final file = await _epub(root, 'resume.epub', 'Resume');
    var interrupted = false;
    wire.beforeRequest = (path) async {
      if (!interrupted && path.contains('/parts/')) {
        interrupted = true;
        wire.offline = true;
        wire.disconnect();
      }
    };
    await expectLater(client.importBook(file), throwsA(isA<DioException>()));
    expect(interrupted, isTrue);
    wire.offline = false;
    wire.beforeRequest = null;
    client.close();
    client = CloudSyncClient(
      baseUrl: origin,
      token: token,
      deviceId: deviceId,
      generation: generation,
      libraryId: libraryId,
      useCertificateTrust: false,
    );
    final result = await client.importBook(file);
    expect(result['bookKey'], isA<String>());
  });

  test(
      'explicit cancellation stops before commit and does not background retry',
      () async {
    final file = await _epub(root, 'cancel.epub', 'Cancel');
    final token = CancelToken();
    final commitsBefore =
        wire.requests.where((r) => r.endsWith('/commit')).length;
    await expectLater(
      client.importBook(file, cancelToken: token, onProgress: (_, __) {
        if (!token.isCancelled) token.cancel('user cancelled import');
      }),
      throwsA(
          isA<DioException>().having(CancelToken.isCancel, 'cancelled', true)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(wire.requests.where((r) => r.endsWith('/commit')).length,
        commitsBefore);
  });
}
