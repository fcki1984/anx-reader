import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late Handler handle;
  final base = Uri.parse('http://127.0.0.1/');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('reader-delivery-');
    app = AnxCloudApp(
        dataDir: root.path,
        webDir: '${root.path}/web',
        foliateDir: '${root.path}/reader');
    handle = app.buildHandler();
  });
  tearDown(() async {
    await app.close();
    await root.delete(recursive: true);
  });

  test('only versioned public modules can skip revalidation on upgrades',
      () async {
    const paths = {
      'web/index.html': '',
      'web/reader-frame.html': 'reader-frame.html',
      'web/book-interactions.js': 'book-interactions.js',
      'reader/src/book.js': 'foliate-js/src/book.js',
      'web/assets/main.js': 'assets/main.js',
    };
    for (final entry in paths.entries) {
      final file = File('${root.path}/${entry.key}');
      await file.create(recursive: true);
      await file.writeAsString('A');
      final uri = base.resolve(entry.value);
      final res = await handle(Request('GET', uri));
      expect(res.headers['cache-control'], 'no-cache');
      expect(await res.readAsString(), 'A');
      final tag = res.headers['etag']!;
      final headers = {'if-none-match': '"other", $tag'};
      final same = await handle(Request('GET', uri, headers: headers));
      expect(same.statusCode, 304);
      expect(same.headers['etag'], tag);
      await file.writeAsString('B');
      final changed = await handle(Request('GET', uri, headers: headers));
      expect(await changed.readAsString(), 'B');
      expect(changed.headers['etag'], isNot(tag));
    }
    final shell = await handle(Request('GET', base.resolve('read/key')));
    expect(shell.headers['cache-control'], 'no-cache');
    expect(await shell.readAsString(), 'B');
    for (final path in [
      'assets/index-BMzPqPGT.js',
      'assets/index-C_P_E0n9.css',
      'engine/abcdef0123456789abcd/src/paginator.js',
    ]) {
      final file = File('${root.path}/web/$path');
      await file.create(recursive: true);
      await file.writeAsString('chunk');
      final res = await handle(Request('GET', base.resolve(path)));
      expect(res.headers['cache-control'], contains('immutable'));
      expect(await res.readAsString(), 'chunk');
    }
    final noAuth = await handle(Request('GET', base.resolve('api/auth/me')));
    expect(noAuth.statusCode, 401);
    expect(noAuth.headers['cache-control'], contains('no-store'));
  });

  test('deleting a replacement notifies open tabs after commit, once',
      () async {
    final device =
        await app.auth.issueDeviceToken(deviceName: 'web', platform: 'web');
    final headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
    final uri = base.resolve('api/reading-data/replacements/demo');
    final received = <String>[];
    final feed = app.eventBus.subscribe(currentSeq: 0).listen((data) {
      final text = utf8.decode(data);
      if (text.contains('event: sync')) received.add(text);
    });
    try {
      final created = await handle(Request('PUT', uri,
          headers: headers,
          body: jsonEncode({
            'data': {
              'find': 'word',
              'replacement': 'other',
              'book': null,
              'regex': false,
              'translation': false,
            }
          })));
      final item = jsonDecode(await created.readAsString());
      expect(created.statusCode, 200, reason: '$item');
      final stale = await handle(Request('DELETE', uri, headers: headers));
      expect(stale.statusCode, 409);
      final deleted = await handle(Request('DELETE', uri, headers: {
        ...headers,
        'x-anx-item-revision': item['revision'],
      }));
      expect(deleted.statusCode, 200);
      final result = jsonDecode(await deleted.readAsString());
      await Future<void>.delayed(Duration.zero);
      expect(received, hasLength(2));
      expect(received.last, contains('id: ${result['seq']}\n'));
      expect(received.last, contains('"type":"reading_data.updated"'));
      expect(received.last, contains('"kind":"replacements"'));
      expect(received.last, contains('"itemKey":"demo"'));
    } finally {
      await feed.cancel();
    }
  });
}
