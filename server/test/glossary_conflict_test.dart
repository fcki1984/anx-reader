import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

void main() {
  test('glossary resolution requires the reviewed heads, including deletions',
      () async {
    final dir = await Directory.systemTemp.createTemp('reader_glossary_');
    final app = AnxCloudApp(dataDir: dir.path);
    final server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    addTearDown(() async {
      await server.close(force: true);
      await app.close();
      await dir.delete(recursive: true);
    });
    final device =
        await app.auth.issueDeviceToken(deviceName: 'web', platform: 'web');
    final headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
    const book = 'md5:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const id = '$book.ja';
    const other = 'md5:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.ja';
    const kind = 'glossaries';
    final url = 'http://127.0.0.1:${server.port}/api/reading-data/$kind';
    final edit = '$url/${Uri.encodeComponent(id)}';
    Future<Map> list() async {
      final result = await http.get(Uri.parse(url), headers: headers);
      expect(result.statusCode, 200);
      return {
        for (final item in jsonDecode(result.body)['items']) item['id']: item
      };
    }

    Future<int> choose(Map item, String stamp) async {
      final result = await http.post(Uri.parse('$edit/resolve'),
          headers: {...headers, 'x-anx-item-revision': item['revision']},
          body: jsonEncode({'stamp': stamp}));
      return result.statusCode;
    }

    ThoughtVersions version(String node, String? term) =>
        ThoughtVersions.initial(
            HlcTimestamp(wallTimeMs: 100, counter: 1, nodeId: node),
            term == null
                ? null
                : jsonEncode({
                    'terms': {'source': term}
                  }));
    final first = version('phone', '甲');
    final second = version('desktop', '乙');
    final removed = version('tablet', null);
    Future<int> sync(Map<String, ThoughtVersions> records) =>
        app.db.writeTxn(() => app.db.putReadingDataRecordsInTxn(
            kind: kind,
            incomingRecords: records.map((k, v) => MapEntry(k, v.toJson())),
            sourceDevice: 'test'));
    await sync({id: first.merge(second), book: second, other: first});
    final pair = (await list())[id];
    expect(pair['hasConflict'], isTrue);
    expect(
        (pair['conflictVersions'] as List)
            .map((v) => v['data']['terms']['source']),
        unorderedEquals(['甲', '乙']));
    final expected = {
      ...headers,
      'x-anx-item-revision': pair['revision'] as String
    };
    expect((await http.delete(Uri.parse(edit), headers: expected)).statusCode,
        409);
    expect(
        (await http.put(Uri.parse(edit),
                headers: expected,
                body: jsonEncode({
                  'data': {
                    'terms': {'a': 'b'}
                  }
                })))
            .statusCode,
        409);
    expect(await choose(pair, 'absent'), 409);
    await sync({id: removed});
    expect(await choose(pair, second.primary.encode()), 409);
    final three = (await list())[id];
    expect(three['conflictVersions'], hasLength(3));
    expect((three['conflictVersions'] as List).where((v) => v['data'] == null),
        hasLength(1));
    expect(await choose(three, second.primary.encode()), 200);
    expect(await choose(three, first.primary.encode()), 409);
    await sync({id: first.merge(removed)});
    final after = await list();
    expect(after[id]['hasConflict'], isFalse);
    expect(after[id]['conflictVersions'], isNull);
    expect(after[id]['data']['terms']['source'], '乙');
    expect(after[book]['data']['terms']['source'], '乙');
    expect(after[other]['data']['terms']['source'], '甲');
    final later = version('later', null);
    await sync({id: later});
    expect(await choose((await list())[id], later.primary.encode()), 200);
    await sync({id: first.merge(second)});
    expect((await list()).containsKey(id), isFalse);
  });
}
