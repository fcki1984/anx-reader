import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/page/online/online_export.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:flutter_test/flutter_test.dart';

class _Picker implements OnlineExportPicker {
  _Picker({this.destination, required this.mobile, required this.windows});

  String? destination;
  @override
  final bool mobile;
  @override
  final bool windows;
  int calls = 0;
  String? mobileSaved;

  @override
  Future<String?> saveDesktop(String fileName, String mime) async {
    calls++;
    return destination;
  }

  @override
  Future<String?> saveMobile(
      String sourcePath, String fileName, String mime) async {
    calls++;
    mobileSaved = sourcePath;
    return destination;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory root;
  late HttpServer server;
  late CloudSyncClient client;
  late OnlineConnection connection;
  late _Picker picker;
  var originalRequests = 0;
  final expected = List.filled(64, 'a').join();
  final original = utf8.encode('synthetic original epub bytes');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('anx-online-export-test-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      if (request.uri.path == '/api/auth/me') {
        request.response.write(jsonEncode({
          'deviceId': 'export-device',
          'libraryId': 'export-library',
          'generation': 'export-generation',
          'latestSeq': 1,
        }));
      } else if (request.uri.path == '/api/books/md5%3Asynthetic' ||
          request.uri.path == '/api/books/md5:synthetic') {
        request.response.write(jsonEncode({
          'bookKey': 'md5:synthetic',
          'filePath': 'file/synthetic.epub',
          'title': 'Synthetic',
          'format': 'epub',
          'fileSha256': expected,
          'fileSizeBytes': original.length,
          'serverSeq': 1,
          'isDeleted': false,
        }));
      } else if (request.uri.path == '/api/books/md5%3Asynthetic/original' ||
          request.uri.path == '/api/books/md5:synthetic/original') {
        originalRequests++;
        request.response.headers.removeAll(HttpHeaders.contentTypeHeader);
        request.response.headers.contentType =
            ContentType('application', 'epub+zip');
        request.response.add(original);
      } else {
        request.response.statusCode = 404;
        request.response.write('{"error":"missing"}');
      }
      await request.response.close();
    });
    client = CloudSyncClient(
      baseUrl: 'http://127.0.0.1:${server.port}',
      token: 'synthetic-token',
      deviceId: 'export-device',
      libraryId: 'export-library',
      generation: 'export-generation',
      useCertificateTrust: false,
    );
    connection = OnlineConnection(client, interval: Duration.zero);
    expect(await connection.connect(), isTrue);
    picker = _Picker(
        destination: '${root.path}/saved.md', mobile: false, windows: true);
    onlineExportPicker = picker;
  });

  tearDown(() async {
    onlineExportPicker = const _ResetPicker();
    connection.dispose();
    client.close();
    await server.close(force: true);
    await root.delete(recursive: true);
  });

  test('text and PNG payloads use the selected path', () async {
    final textPath = '${root.path}/saved.md';
    expect(
        await exportOnlineFile(
            connection,
            {
              'type': 'export',
              'kind': 'text',
              'fileName': 'notes.md',
              'mimeType': 'text/markdown;charset=utf-8',
              'content': '# synthetic notes',
            },
            () => true),
        isTrue);
    expect(await File(textPath).readAsString(), '# synthetic notes');

    picker.destination = '${root.path}/card.png';
    expect(
        await exportOnlineFile(
            connection,
            {
              'type': 'export',
              'kind': 'image',
              'fileName': 'card.png',
              'mimeType': 'image/png',
              'base64': base64Encode([137, 80, 78, 71, 13, 10, 26, 10, 1, 2]),
            },
            () => true),
        isTrue);
    expect(await File(picker.destination!).readAsBytes(),
        [137, 80, 78, 71, 13, 10, 26, 10, 1, 2]);
  });

  test('original is streamed by Dart and bound to the current edition',
      () async {
    final target = '${root.path}/book.epub';
    picker.destination = target;
    expect(
        await exportOnlineFile(
            connection,
            {
              'type': 'export',
              'kind': 'bookOriginal',
              'bookKey': 'md5:synthetic',
              'expectedSha256': expected,
              'fileName': 'book.epub',
              'mimeType': 'application/epub+zip',
            },
            () => true),
        isTrue);
    expect(await File(target).readAsBytes(), original);
    expect(picker.mobileSaved, isNull);
  });

  test('a stale original version is rejected before opening the save dialog',
      () async {
    final calls = picker.calls;
    final originals = originalRequests;
    expect(
        await exportOnlineFile(
            connection,
            {
              'type': 'export',
              'kind': 'bookOriginal',
              'bookKey': 'md5:synthetic',
              'expectedSha256': List.filled(64, 'b').join(),
              'fileName': 'book.epub',
              'mimeType': 'application/epub+zip',
            },
            () => true),
        isFalse);
    expect(originalRequests, originals);
    expect(picker.calls, calls);
  });

  test('picker cancellation and stale visits do not write a file', () async {
    picker.destination = null;
    expect(
        await exportOnlineFile(
            connection,
            {
              'type': 'export',
              'kind': 'text',
              'fileName': 'cancelled.txt',
              'mimeType': 'text/plain',
              'content': 'not saved',
            },
            () => true),
        isFalse);
    expect(await File('${root.path}/cancelled.txt').exists(), isFalse);
    final calls = picker.calls;
    expect(
        await exportOnlineFile(
            connection,
            {
              'type': 'export',
              'kind': 'text',
              'fileName': 'stale.txt',
              'mimeType': 'text/plain',
              'content': 'not saved',
            },
            () => false),
        isFalse);
    expect(picker.calls, calls);
  });

  test('Windows refuses an existing destination without changing it', () async {
    final existing = File('${root.path}/existing.txt')
      ..writeAsStringSync('keep existing');
    picker.destination = existing.path;
    expect(
        await exportOnlineFile(
            connection,
            {
              'type': 'export',
              'kind': 'text',
              'fileName': 'existing.txt',
              'mimeType': 'text/plain',
              'content': 'replacement',
            },
            () => true),
        isFalse);
    expect(existing.readAsStringSync(), 'keep existing');
  });

  test(
      'untrusted destinations and oversized bridge payloads never open a picker',
      () async {
    final calls = picker.calls;
    expect(
        await exportOnlineFile(
            connection,
            {
              'type': 'export',
              'kind': 'text',
              'fileName': '../escape.txt',
              'mimeType': 'text/plain',
              'content': 'bad path',
            },
            () => true),
        isFalse);
    expect(
        await exportOnlineFile(
            connection,
            {
              'type': 'export',
              'kind': 'text',
              'fileName': 'large.txt',
              'mimeType': 'text/plain',
              'content': 'x' * (12 * 1024 * 1024 + 1),
            },
            () => true),
        isFalse);
    expect(picker.calls, calls);
  });
}

class _ResetPicker implements OnlineExportPicker {
  const _ResetPicker();
  @override
  bool get mobile => false;
  @override
  bool get windows => false;
  @override
  Future<String?> saveDesktop(String fileName, String mime) async => null;
  @override
  Future<String?> saveMobile(
          String sourcePath, String fileName, String mime) async =>
      null;
}
