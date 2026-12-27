import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/import/anx_dir_importer.dart';
import 'package:anx_cloud_server/import/legacy_conversations.dart';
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

List<Document> samples() =>
    [for (final row in nativeRows()) row..remove('interruption')];

Document snapshot(String device, List rows) => {
      'schemaVersion': 2,
      'deviceId': device,
      'tombstones': {},
      'conversations': rows,
    };

void main() {
  test('only identical plain v2 checkpoints receive both markers on import',
      () {
    for (final row in samples()) {
      final before = jsonEncode(row);
      final history = LegacyConversations();
      for (final device in ['A', 'B']) {
        history.read(snapshot(device, [jsonDecode(before)]), device: device);
      }
      history.finish();
      final original = history.bundle(0)['conversations'].single;
      final base = ConversationCodec.web(original, 1);
      expect(base['readOnly'], true);
      expect(
          ConversationCodec.web(
              {...row, 'interruption': 'interrupted'}, 1)['readOnly'],
          true);
      final imported = history
          .bundle(0, importing: true)['conversations']
          .single as Document;
      final web = ConversationCodec.web(imported, 1);
      expect(web['readOnly'], false);
      expect(web['messages'].last['interruption'], 'interrupted');
      expect(web['messages'].last['content'], row['messages'].last['content']);
      expect(
          ConversationCodec.questionForRetry(web, web['messages'].last['id']),
          row['messages'].length - 2);
      expect(ConversationCodec.cleanupVersion(imported),
          ConversationCodec.cleanupVersion(original));
      expect(ConversationCodec.messageVersions(imported),
          ConversationCodec.messageVersions(original));
      expect(jsonEncode(history.bundle(0)['conversations'].single), before);
      final meta = imported.remove('_webMeta') as List;
      expect(meta.take(meta.length - 1), everyElement(isNull));
      expect(imported, {...row, 'interruption': 'interrupted'});
    }
  });
  test(
      'branches, different peers, other formats and invalid data stay protected',
      () {
    final row = samples().first;
    final q = row['messages'].first, a = row['messages'].last;
    for (final other in <Document>[
      {
        ...row,
        'messageParents': {'1': -1}
      },
      {
        ...row,
        'messages': [q, a, a],
        'messageParents': {'2': 0}
      },
      {
        ...row,
        'messages': [a, a]
      },
      {
        ...row,
        'messages': [
          {'type': 'human', 'content': 'old'},
          a
        ]
      },
      {
        ...row,
        'messages': [
          {
            'type': 'human',
            'content': {'type': 'text', 'content': ' '}
          },
          a
        ]
      },
      {
        ...row,
        'messages': [
          q,
          {
            ...a,
            'toolCalls': [
              {'name': 'call', 'argumentsRaw': '{}', 'id': 'tool'}
            ]
          }
        ]
      },
      {
        ...row,
        'attachmentHashes': {'0': 'missing'}
      },
      {...row, '_webMeta': []},
      {...row, 'interruption': 'stopped'},
      {...row, 'completed': true},
    ]) {
      final history = LegacyConversations()
        ..read(snapshot('A', [jsonDecode(jsonEncode(other))]), device: 'A')
        ..finish();
      expect(history.bundle(0, importing: true), history.bundle(0));
    }
    for (final doc in [
      snapshot('A', [row])..remove('schemaVersion'),
      {
        'conversations': [row]
      },
      [row]
    ]) {
      final history = LegacyConversations()
        ..read(doc, device: 'A')
        ..finish();
      expect(history.bundle(0, importing: true), history.bundle(0));
    }
    final mixed = LegacyConversations()
      ..read(snapshot('A', [row]), device: 'A')
      ..read(
          snapshot('B', [
            {...row, 'updatedAt': 123456}
          ]),
          device: 'B')
      ..finish();
    expect(mixed.bundle(0, importing: true), mixed.bundle(0));
    final deleted = LegacyConversations()
      ..read(snapshot('A', [row]), device: 'A')
      ..read({
        ...snapshot('B', []),
        'tombstones': {row['id']: 100}
      }, device: 'B')
      ..finish();
    expect(deleted.bundle(0, importing: true)['conversations'], isEmpty);
    final cleared = LegacyConversations()
      ..read({
        ...snapshot('A', [row]),
        'ordinaryClears': {
          row['id']: [ConversationCodec.cleanupVersion(row)]
        }
      }, device: 'A')
      ..finish();
    expect(cleared.bundle(0, importing: true)['conversations'], isEmpty);
    expect(
        () => LegacyConversations().read(
            snapshot('A', [
              {
                ...row,
                'messages': [
                  q,
                  {'type': 'ai', 'content': 18}
                ]
              }
            ]),
            device: 'A'),
        throwsFormatException);
  });

  test(
      'one-time import, stable replay and native round trip, explicit retry only',
      () async {
    final root = await Directory.systemTemp.createTemp('anx-import-chat-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/anx');
    final inputs = <File, String>{};
    for (final d in ['A', 'B']) {
      final f = File('${source.path}/sync_v2/devices/$d/ai_history.json')
        ..createSync(recursive: true);
      inputs[f] = jsonEncode(snapshot(d, samples()));
      f.writeAsStringSync(inputs[f]!);
    }
    final frozen =
        jsonDecode(File('test/fixtures/frozen/export.json').readAsStringSync());
    const state = 'sync_v2/devices/A/state.json';
    File('${source.path}/$state')
        .writeAsStringSync(jsonEncode(frozen['anx/$state']));
    const epub = 'data/file/test.epub';
    (File('${source.path}/$epub')..createSync(recursive: true))
        .writeAsBytesSync(base64Decode(frozen['anx/$epub']));
    final app = AnxCloudApp(dataDir: '${root.path}/hub');
    addTearDown(app.close);
    final db = app.db;
    final importer = AnxDirImporter(db: db, blobStore: app.blobStore);
    final preview = await importer.importDirectory(source.path, dryRun: true);
    expect(preview.errors, isEmpty);
    expect(db.latestSeq, 0);
    Future<ImportReport> apply() => importer.importDirectory(source.path,
        expectedFingerprint: preview.fingerprint);
    final applied = await apply();
    expect(applied.applied, true, reason: applied.errors.toString());
    List<Map> records() => db.db
        .select(
            'SELECT session_id,hlc,server_seq,payload_json FROM ai_sessions ORDER BY session_id')
        .map((r) => Map.of(r))
        .toList();
    final saved = records(), seq = db.latestSeq;
    expect(saved, hasLength(2));
    expect((await apply()).alreadyApplied, true);
    expect(db.latestSeq, seq);
    expect(records(), saved);
    for (final e in inputs.entries) expect(e.key.readAsStringSync(), e.value);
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
    for (final row in samples()) {
      final stored =
          history['conversations'].singleWhere((r) => r['id'] == row['id']);
      expect(stored, {...row, 'interruption': 'interrupted'});
    }
    final live = {...samples().first, 'id': 'live'};
    await ok('sync/ai-history', method: 'PUT', data: {
      'baseRevision': history['revision'],
      'conversations': [...nativeRows(), live]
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
      final run = await Process.run('node', [
        '../scripts/cloud_browser_import_chat.mjs'
      ], environment: {
        'IMPORT_CHAT_ORIGIN': origin,
        'IMPORT_CHAT_AUTH': headers['authorization']!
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
    final after = records();
    expect((await apply()).alreadyApplied, true);
    expect(records(), after);
    expect(await get('live'), active);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
