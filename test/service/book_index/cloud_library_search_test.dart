import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/book_index/cloud_library_search.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer server;
  late CloudSyncClient client;
  late List<Uri> calls;
  late FutureOr<Map> Function(Uri) respond;

  Map hit(String text) => {
        'entityType': 'passage',
        'bookKey': 'md5:${'f' * 32}',
        'fileSha256': 'e' * 64,
        'title': '合成书库',
        'chapter': '第 1 页',
        'format': 'pdf',
        'locator': 'epubcfi(/6/2)',
        'preview': text,
      };

  Map page(List<String> texts, {bool more = false}) => {
        'status': {'indexedBooks': 2, 'totalBooks': 2, 'pdfGapBooks': 1},
        'hasMore': more,
        'hits': texts.map(hit).toList(),
      };

  setUp(() async {
    calls = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      calls.add(request.uri);
      expect(request.method, 'GET');
      expect(request.headers.value('authorization'), 'Bearer fixture');
      expect(request.headers.value('x-anx-library'), 'test-library');
      expect(request.headers.value('x-anx-generation'), 'generation');
      expect(await utf8.decoder.bind(request).join(), isEmpty);
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(await respond(request.uri)));
      await request.response.close();
    });
    client = CloudSyncClient(
      baseUrl: 'http://127.0.0.1:${server.port}',
      token: 'fixture',
      deviceId: 'phone',
      libraryId: 'test-library',
      generation: 'generation',
      useCertificateTrust: false,
    );
    SyncClientFactory.setClientForTesting(client);
  });

  tearDown(() async {
    SyncClientFactory.resetCurrentClient();
    client.close();
    await server.close(force: true);
  });

  test(
      'explicit search is read-only, scoped, paginated and filters older servers',
      () async {
    respond = (uri) => uri.queryParameters['offset'] == '0'
        ? page(['江上 云影', '江上只有云影'], more: true)
        : page(['江上\n云影飘过']);
    final search = CloudLibrarySearch('江上 云影', semantic: false);
    expect(calls, isEmpty);
    await search.run(() {});
    expect(search.failed, isFalse);
    expect(calls.single.path, '/api/search');
    expect(calls.single.queryParameters, {
      'q': '江上 云影',
      'scope': 'passages',
      'exact': '1',
      'limit': '20',
      'offset': '0',
    });
    expect(search.direct.single.text, '江上 云影');
    expect(search.hasMore, isTrue);
    expect(search.total, 2);
    expect(search.partial, isTrue);
    await search.run(() {});
    expect(calls.last.queryParameters['offset'], '2');
    expect(search.direct.last.text, '江上\n云影飘过');
    expect(search.hasMore, isFalse);
    expect(calls.length, 2);
  });

  test('optional related passages keep exact hits when the model is disabled',
      () async {
    for (final selected in ['off', 'local-fixture']) {
      calls.clear();
      respond = (uri) {
        if (uri.path.endsWith('semantic')) {
          return {
            'selected': selected,
            'models': [
              {'key': 'local-fixture', 'readyBooks': 1, 'available': true}
            ],
            'books': 2
          };
        }
        if (uri.queryParameters['semanticModel'] == 'local-fixture') {
          return page(['江上云影', '河畔的烟雨']);
        }
        return page(['江上云影']);
      };
      final search = CloudLibrarySearch('江上', semantic: true);
      await search.run(() {});
      expect(search.failed, isFalse);
      expect(search.direct.single.text, '江上云影');
      expect(search.semanticFailed, selected == 'off');
      expect(calls[1].path, '/api/search/semantic');
      if (selected == 'off') {
        expect(calls.length, 2);
        expect(search.related, isEmpty);
      } else {
        expect(calls.length, 3);
        expect(calls.last.queryParameters.containsKey('exact'), isFalse);
        expect(search.related.single.text, '河畔的烟雨');
        expect(search.semanticBooks, 1);
        expect(search.semanticTotal, 2);
      }
    }
  });

  test('cancelled or disconnected requests cannot publish into another library',
      () async {
    for (final cancel in [true, false]) {
      final entered = Completer<void>();
      final release = Completer<void>();
      respond = (uri) async {
        entered.complete();
        await release.future;
        return page(['江上云影']);
      };
      final search = CloudLibrarySearch('江上', semantic: true);
      final result = search.run(() {});
      await entered.future.timeout(const Duration(seconds: 5));
      if (cancel) {
        search.stop();
      } else {
        SyncClientFactory.setClientForTesting(null);
      }
      release.complete();
      await result;
      expect(search.current, isFalse);
      expect(search.direct, isEmpty);
      expect(search.related, isEmpty);
    }
    expect(calls.length, 2);
  });
}
