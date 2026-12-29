import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/import/book_importer.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

// Exact wire order is also checked after Flutter hydration and serialization.
List<Document> nativeRows() =>
    (jsonDecode(File('test/fixtures/import_chat.json').readAsStringSync())
            as List)
        .cast<Document>();

Document checkpoint(Document row) => {
      '_webMeta': [
        for (int i = 1; i < row['messages'].length; i++) null,
        {'interruption': 'interrupted'},
      ],
      ...row,
    };

void main() {
  test('native checkpoints require both markers for explicit web retry', () {
    for (final row in nativeRows()) {
      final original = {...row}..remove('interruption');
      expect(ConversationCodec.web(original, 1)['readOnly'], true);
      expect(ConversationCodec.web(row, 1)['readOnly'], true);
      final marked = checkpoint(row);
      final web = ConversationCodec.web(marked, 1);
      expect(web['readOnly'], false);
      expect(web['messages'].last['interruption'], 'interrupted');
      expect(web['messages'].last['content'], row['messages'].last['content']);
      expect(
          ConversationCodec.questionForRetry(web, web['messages'].last['id']),
          row['messages'].length - 2);
      expect(ConversationCodec.cleanupVersion(marked),
          ConversationCodec.cleanupVersion(original));
      expect(ConversationCodec.messageVersions(marked),
          ConversationCodec.messageVersions(original));
    }
  });

  test('native checkpoint round trip, explicit retry only', () async {
    final root = await Directory.systemTemp.createTemp('anx-native-chat-');
    addTearDown(() => root.delete(recursive: true));
    final app = AnxCloudApp(dataDir: '${root.path}/hub');
    addTearDown(app.close);
    final db = app.db;
    final book = await BookImporter(db, app.blobStore, app.comics).add(
        fileName: '合成读本.txt',
        bytes: utf8.encode('第一章 合成数据\n为何远行？'),
        device: 'fixture');
    final rows = [
      for (final row in nativeRows())
        {...row, 'bookKey': book.book.record.bookKey}
    ];
    await db.writeTxn(() {
      db.putAiHistoryBundleInTxn(sourceDevice: 'fixture', bundle: {
        'baseRevision': db.historyRevision,
        'conversations': [for (final row in rows) checkpoint(row)]
      });
    });
    List<Map> records() => db.db
        .select(
            'SELECT session_id,hlc,server_seq,payload_json FROM ai_sessions ORDER BY session_id')
        .map((r) => Map.of(r))
        .toList();
    final saved = records();
    expect(saved, hasLength(2));
    final server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    final token =
        await app.auth.issueDeviceToken(deviceName: 'fixture', platform: 'web');
    final origin = 'http://127.0.0.1:${server.port}';
    final headers = {
      'authorization': 'Bearer ${token.token}',
      'x-anx-library': db.libraryId,
      'x-anx-generation': db.generation,
      'content-type': 'application/json'
    };
    Future<http.Response> call(String path,
        {Object? data, String method = 'GET'}) async {
      final r = http.Request(method, Uri.parse('$origin/api/$path'))
        ..headers.addAll(headers);
      if (data != null) r.body = jsonEncode(data);
      return http.Response.fromStream(await r.send());
    }

    Future<Document> ok(String path,
        {Object? data, String method = 'GET'}) async {
      final r = await call(path, data: data, method: method);
      expect(r.statusCode, 200, reason: r.body);
      return jsonDecode(utf8.decode(r.bodyBytes));
    }

    final model = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => model.close(force: true));
    final prompts = <String>[];
    model.listen((req) async {
      prompts.add(await utf8.decoder.bind(req).join());
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'choices': [
          {
            'message': {'content': 'fixture reply ${prompts.length}'}
          }
        ]
      }));
      await req.response.close();
    });
    await ok('services/config', method: 'PUT', data: {
      'ai': {
        'activeProviderId': 'offline',
        'providers': [
          {
            'id': 'offline',
            'model': 'text',
            'name': 'fixture',
            'apiKey': 'fixture',
            'protocol': 'openai',
            'baseUrl': 'http://127.0.0.1:${model.port}/v1'
          }
        ]
      }
    });
    final history = await ok('sync/ai-history');
    for (final row in rows) {
      final stored =
          history['conversations'].singleWhere((r) => r['id'] == row['id']);
      expect(stored, row);
    }
    final live = {...rows.first, 'id': 'live'}..remove('interruption');
    await ok('sync/ai-history', method: 'PUT', data: {
      'baseRevision': history['revision'],
      'conversations': [...rows, live]
    });
    expect(records().where((r) => r['session_id'] != 'live'), saved);
    Future<Document> get(String id) async =>
        (await ok('ai/sessions'))['sessions'].singleWhere((s) => s['id'] == id);
    final active = await get('live');
    expect(active['readOnly'], true);
    Future<http.Response> retry(Document session) =>
        call('ai/chat/stream', method: 'POST', data: {
          'sessionId': session['id'],
          'bookKey': session['bookKey'],
          'revision': session['revision'],
          'retryMessageId': session['messages'].last['id'],
          'messages': [
            {'role': 'user', 'content': 'substituted question'}
          ]
        });
    expect((await retry(active)).statusCode, 409);
    final empty = await get('placeholder');
    final partial = await get('unfinished');
    expect(empty['messages'].last['content'], '');
    expect(partial['messages'].last['content'], '写下的前半句');
    expect(prompts, isEmpty);
    if (Platform.environment['IMPORT_CHAT_BROWSER'] == '1') {
      final web = await app.auth.createWebSession(
          deviceName: 'Import browser', userAgent: 'synthetic browser');
      final run = await Process.run('node', [
        '../scripts/cloud_browser_import_chat.mjs'
      ], environment: {
        'IMPORT_CHAT_ORIGIN': origin,
        'IMPORT_CHAT_SESSION': web.sessionToken
      });
      print(run.stdout);
      expect(run.exitCode, 0, reason: run.stderr.toString());
    } else {
      final reply = await retry(empty);
      expect(reply.statusCode, 200, reason: reply.body);
      expect(reply.body, contains('event: done'));
      final next = await ok('ai/sessions/unfinished', method: 'PUT', data: {
        ...partial,
        'messages': [
          ...partial['messages'],
          {'id': 'more', 'role': 'user', 'content': '新的追问'}
        ]
      });
      final follow = await call('ai/chat/stream', method: 'POST', data: {
        'sessionId': partial['id'],
        'bookKey': partial['bookKey'],
        'revision': next['seq'],
        'messages': [
          {'role': 'user', 'content': 'substituted question'}
        ]
      });
      expect(follow.statusCode, 200, reason: follow.body);
    }
    expect(prompts, hasLength(2));
    expect(prompts.first, contains('再解释一次？'));
    expect(prompts.first, isNot(contains('substituted question')));
    expect(prompts.last, contains('新的追问'));
    expect(prompts.last, contains('写下的前半句'));
    expect((await retry(empty)).statusCode, 409);
    expect(prompts, hasLength(2));
    final regenerated = await get('placeholder'),
        continued = await get('unfinished');
    expect(regenerated['messages'], hasLength(13));
    expect(regenerated['messages'].last['parent'], 10);
    expect(regenerated['messages'][11], empty['messages'].last);
    expect(continued['messages'], hasLength(4));
    expect(continued['messages'][1], partial['messages'].last);
    expect(await get('live'), active);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
