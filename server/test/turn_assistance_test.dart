import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/turn_assistance.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

void main() {
  const first = {
    'role': 'user',
    'id': 'q',
    'content':
        '「private selection\nanother line」\n> quote\n[tag]\nHow do I read it?'
  };
  const second = {
    'role': 'assistant',
    'id': 'a',
    'content': '<think>private reasoning</think>Choose one paragraph.'
  };
  const pair = [first, second];
  const image =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==';
  test(
      'only the two visible messages can be used, no stale or interrupted completion',
      () {
    Document session(List messages) => ConversationCodec.web(
        {'id': 's', 'messages': messages, 'updatedAtMs': 100}, 1);
    final turn = TurnAssistance.fromSession(session(pair), 'a', title: true)!;
    expect(jsonDecode(turn.input),
        {'question': 'How do I read it?', 'answer': 'Choose one paragraph.'});
    expect(TurnAssistance.fromSession(session(pair), 'other', title: false),
        isNull);
    expect(
        TurnAssistance.fromSession({...session(pair), 'customTitle': '手改'}, 'a',
            title: true),
        isNull);
    expect(
        TurnAssistance.fromSession(session([...pair, ...pair]), 'a',
            title: true),
        isNull);
    expect(
        TurnAssistance.fromSession(
            session([
              first,
              {...second, 'interruption': 'stopped'}
            ]),
            'a',
            title: false),
        isNull);
    expect(
        TurnAssistance.suggestions(
            '["why?","why?","Next",123,"","More?","ignored"]'),
        ['why?', 'Next', 'More?']);
    expect(() => TurnAssistance.applyTitle({}, '{"title":""}'),
        throwsFormatException);
  });
  for (final protocol in ['openai', 'responses', 'anthropic', 'gemini']) {
    test(
        '$protocol sends one current image only and never forwards it on a later turn',
        () async {
      final session = ConversationCodec.native({
        'id': 's',
        'updatedAtMs': 100,
        'messages': [
          {...first, 'upload': image}
        ]
      });
      final saved = ConversationCodec.web(session, 6);
      expect(jsonEncode(saved), isNot(contains(image)));
      final file = ConversationCodec.checkedImage(
          ConversationCodec.parts(session['messages'].single).last['data']);
      final seen = <Map>[];
      final mock = MockClient((request) async {
        seen.add(jsonDecode(request.body));
        final reply = switch (protocol) {
          'gemini' => {
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': 'ok'}
                    ]
                  }
                }
              ]
            },
          'responses' => {
              'output': [
                {
                  'type': 'message',
                  'content': [
                    {'type': 'output_text', 'text': 'ok'}
                  ]
                }
              ]
            },
          'anthropic' => {
              'content': [
                {'type': 'text', 'text': 'ok'}
              ]
            },
          _ => {
              'choices': [
                {
                  'message': {'content': 'ok'}
                }
              ]
            },
        };
        return http.Response(jsonEncode(reply), 200,
            headers: {'content-type': 'application/json'});
      });
      addTearDown(mock.close);
      final provider = {
        'protocol': protocol,
        'baseUrl': 'http://localhost.invalid/v1',
        'model': 'read',
        'effort': 'medium'
      };
      Future<void> run(Document doc, bool send) => streamModel(mock,
          provider: provider,
          systemPrompt: 'test',
          images: send ? [file] : [],
          messages: ConversationCodec.prompt(doc, includeCurrentImage: send),
          onDelta: (text) => expect(text, 'ok'));
      await run(saved, true);
      await run({
        ...saved,
        'messages': [
          ...saved['messages'],
          second,
          {'role': 'user', 'content': 'Then?'}
        ]
      }, false);
      expect(seen, hasLength(2));
      final wire = jsonEncode(seen.first);
      expect(image.allMatches(wire), hasLength(1));
      expect(
          wire,
          contains(switch (protocol) {
            'gemini' => 'inlineData',
            'responses' => 'input_image',
            'anthropic' => 'media_type',
            _ => 'image_url'
          }));
      expect(jsonEncode(seen.last), isNot(contains(image)));
      expect(jsonEncode(seen.last), contains('Image omitted'));
      if (protocol == 'responses')
        expect(seen.first['reasoning'], {'effort': 'medium'});
      if (protocol == 'openai')
        expect(seen.first['reasoning_effort'], 'medium');
      if (protocol == 'anthropic' || protocol == 'gemini')
        expect(wire, isNot(contains('reasoning_effort')));
    });
  }
  group('authenticated local conversation with two explicit extra routes', () {
    late Directory dir;
    late AnxCloudApp app;
    late HttpServer server, upstream;
    late Map<String, String> headers;
    late String origin;
    final requests = <Map>[];
    Completer<void>? waiting, release;
    const fakeKey = 'synthetic-key-for-aux-test';
    const sid = 'draft-01';
    Future<http.Response> call(String method, String path,
        [Object? value]) async {
      final r = http.Request(method, Uri.parse('$origin/api/$path'))
        ..headers.addAll(headers);
      if (value != null) r.body = jsonEncode(value);
      return http.Response.fromStream(await r.send());
    }

    Future<Json> getJson(String method, String path, [Object? value]) async {
      final response = await call(method, path, value);
      expect(response.statusCode, 200, reason: response.body);
      return jsonDecode(utf8.decode(response.bodyBytes));
    }

    Future<Json> putChat([Object? extra]) =>
        getJson('PUT', 'ai/sessions/$sid', {
          'title': 'Before',
          'messages': pair,
          if (extra != null) ...extra as Map
        });
    test(
        'retry is a sibling, reuses only the selected question and explicitly included image',
        () async {
      final s = await putChat({
        'messages': [
          {...first, 'upload': image},
          second,
          {
            'role': 'user',
            'content': 'This later branch is unrelated.',
            'id': 'q2'
          },
          {'role': 'assistant', 'content': 'Other branch', 'id': 'a2'},
        ],
      });
      Future<http.Response> retry(int revision, String id,
              {bool picture = false}) =>
          call('POST', 'ai/chat/stream', {
            'sessionId': sid,
            'revision': revision,
            'retryMessageId': id,
            'sendImage': picture,
            'messages': [
              {'role': 'user', 'content': 'Do not trust the browser text'}
            ],
          });
      expect((await retry(s['seq'], 'a')).statusCode, 409);
      expect(requests, isEmpty);
      final reply = await retry(s['seq'], 'a2');
      expect(reply.statusCode, 200);
      expect(reply.body, contains('event: done'));
      expect(jsonEncode(requests.single),
          contains('This later branch is unrelated'));
      expect(jsonEncode(requests.single),
          isNot(contains('Do not trust the browser')));
      expect(jsonEncode(requests.single), isNot(contains('Other branch')));
      expect(jsonEncode(requests.single), isNot(contains(image)));
      final session = (await getJson('GET', 'ai/sessions'))['sessions'].single;
      expect(session['messages'], hasLength(5));
      expect(session['messages'].last['parent'], 2);
      expect(session['leaves'], [3, 4]);
      expect((await retry(s['seq'], 'a2')).statusCode, 409);
      expect(requests, hasLength(1));
      final newChat = await getJson('PUT', 'ai/sessions/picture', {
        'messages': [
          {...first, 'upload': image},
          second
        ]
      });
      final a = await call('POST', 'ai/chat/stream', {
        'sessionId': 'picture',
        'revision': newChat['seq'],
        'retryMessageId': 'a',
        'sendImage': true,
        'messages': [first],
      });
      expect(a.body, contains('event: done'));
      expect(image.allMatches(jsonEncode(requests.last)), hasLength(1));
      expect(
          jsonEncode(requests.last), isNot(contains('Choose one paragraph')));
    });

    Json aux(int rev) => {
          'sessionId': sid,
          'revision': rev,
          'messageId': 'a',
          'title': true,
          'expectedTitleModel': '["site","cheap"]',
          'titleTarget':
              jsonEncode(['http://127.0.0.1:${upstream.port}/v1', 'openai']),
          'followUp': '["site","suggest"]',
          'followUpTarget':
              jsonEncode(['http://127.0.0.1:${upstream.port}/v1', 'openai'])
        };
    setUp(() async {
      requests.clear();
      waiting = null;
      release = null;
      dir = await Directory.systemTemp.createTemp('turn-extra');
      app = AnxCloudApp(dataDir: dir.path);
      server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
      origin = 'http://127.0.0.1:${server.port}';
      final device =
          await app.auth.issueDeviceToken(deviceName: 'web', platform: 'web');
      headers = {
        'authorization': 'Bearer ${device.token}',
        'x-anx-library': app.db.libraryId,
        'x-anx-generation': app.db.generation,
        'content-type': 'application/json'
      };
      upstream = await HttpServer.bind('127.0.0.1', 0);
      upstream.listen((req) async {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
        requests.add(body);
        if (waiting != null && !waiting!.isCompleted) waiting!.complete();
        if (release != null) await release!.future;
        final reply = body['model'] == 'cheap'
            ? '{"title":"从小段开始","tags":["#读法","读法","入门"]}'
            : '["如何判断主旨？","可以举个例子吗？"]';
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'choices': [
            {
              'message': {'content': reply}
            }
          ]
        }));
        await req.response.close();
      });
      final updated = await getJson('PUT', 'services/config', {
        'ai': {
          'activeProviderId': 'site',
          'providers': [
            {
              'id': 'site',
              'protocol': 'openai',
              'name': 'local',
              'apiKey': fakeKey,
              'model': 'expensive',
              'models': ['cheap', 'cheap', 'suggest'],
              'baseUrl': 'http://127.0.0.1:${upstream.port}/v1'
            }
          ],
          'routes': {
            'title': {'id': 'site', 'model': 'cheap'}
          },
          'efforts': {'title': 'low'}
        },
        'mineru': {'apiKey': fakeKey, 'baseUrl': 'https://mineru.net'}
      });
      expect(jsonEncode(updated), isNot(contains(fakeKey)));
      final masked = await getJson('GET', 'services/config');
      expect(masked['ai']['scenes']['title']['model'], 'cheap');
      expect(masked['ai']['providers'].single['models'],
          unorderedEquals(['cheap', 'expensive', 'suggest']));
      expect(masked['mineru']['hasApiKey'], true);
      expect(jsonEncode(masked), isNot(contains(fakeKey)));
    });
    tearDown(() async {
      if (release != null && !release!.isCompleted) release!.complete();
      await upstream.close(force: true);
      await server.close(force: true);
      await app.close();
      await dir.delete(recursive: true);
    });
    test(
        'opt-in uses only the chosen models, tags persist, suggestions are transient and edits survive',
        () async {
      await getJson('PATCH', 'preferences/ai', {
        'aiReadingPersona': 'scholar',
        'aiCustomSystemPrompt': 'PERSONAL INSTRUCTION'
      });
      final saved = await putChat();
      final list = await getJson('GET', 'ai/sessions');
      expect(list['sessions'].single['title'], 'Before');
      expect(requests, isEmpty);
      final prompt = {...aux(saved['seq']), 'followUpEffort': 'high'};
      final named = await getJson('POST', 'ai/turn-assistance', prompt);
      expect(named['unavailable'], isEmpty);
      expect(named['suggestions'], ['如何判断主旨？', '可以举个例子吗？']);
      expect(requests.map((r) => r['model']),
          unorderedEquals(['cheap', 'suggest']));
      for (final r in requests) {
        expect(r['tools'], isNull);
        expect(r['messages'], hasLength(2));
        expect(r['reasoning_effort'], r['model'] == 'cheap' ? 'low' : 'high');
        expect(
            jsonEncode(r),
            isNot(anyOf(contains('private'), contains('PERSONAL INSTRUCTION'),
                contains('scholar'))));
        expect(jsonDecode(r['messages'][1]['content']), {
          'question': 'How do I read it?',
          'answer': 'Choose one paragraph.'
        });
      }
      final session = (await getJson('GET', 'ai/sessions'))['sessions'].single;
      expect(session['title'], '从小段开始');
      expect(session['generatedTags'], ['读法', '入门']);
      expect(session['revision'], named['revision']);
      expect(jsonEncode(session), isNot(contains('可以举个例子吗')));
      await putChat({
        ...session,
        'customTitle': '手改',
        'customTags': ['个人']
      });
      final restored = (await getJson('GET', 'ai/sessions'))['sessions'].single;
      expect(restored['customTitle'], '手改');
      expect(restored['title'], '从小段开始');
      expect(
          (await call('POST', 'ai/turn-assistance', prompt)).statusCode, 409);
      expect(requests, hasLength(2));
    });
    test('lost race cannot clobber a renamed session', () async {
      final turn = await putChat();
      waiting = Completer();
      release = Completer();
      final task = call('POST', 'ai/turn-assistance', aux(turn['seq']));
      await waiting!.future.timeout(const Duration(seconds: 5));
      await putChat({...turn['session'], 'customTitle': 'Keep this'});
      release!.complete();
      expect((await task).statusCode, 409);
      expect(
          (await getJson('GET', 'ai/sessions'))['sessions']
              .single['customTitle'],
          'Keep this');
    });
    test(
        'reusing model names after an endpoint or protocol change requires opt-in again',
        () async {
      final saved = await putChat();
      final prompt = aux(saved['seq']);
      for (final target in [
        null,
        jsonEncode(['http://127.0.0.1:${upstream.port}/v1', 'responses']),
        jsonEncode(['http://127.0.0.1:${upstream.port}/other', 'openai']),
      ]) {
        final response = await getJson('POST', 'ai/turn-assistance',
            {...prompt, 'titleTarget': target, 'followUpTarget': target});
        expect(requests, isEmpty);
        expect(response['unavailable'], unorderedEquals(['title', 'followUp']));
        expect(response['revision'], saved['seq']);
      }
      final response = await getJson(
          'POST', 'ai/turn-assistance', {...prompt, 'titleTarget': ''});
      expect(response['unavailable'], ['title']);
      expect(response['suggestions'], isNotEmpty);
      expect(requests.map((row) => row['model']).toList(), ['suggest']);
    });

    test('missing or changed models do not silently use the default', () async {
      final saved = await putChat();
      final prompt = aux(saved['seq']);
      final result = await getJson('POST', 'ai/turn-assistance', {
        ...prompt,
        'expectedTitleModel': '["site","other"]',
        'followUp': '["site","removed"]'
      });
      expect(result['unavailable'], unorderedEquals(['title', 'followUp']));
      expect(
          (await call('POST', 'ai/compress', {
            'sessionId': sid,
            'revision': saved['seq'],
            'tip': 1,
            'providerId': 'site',
            'model': 'removed'
          }))
              .statusCode,
          400);
      expect(requests, isEmpty);
      final updated = await getJson('PUT', 'services/config', {
        'mineru': {'baseUrl': 'https://new-site.invalid'}
      });
      expect(updated['config']['mineru']['hasApiKey'], false);
      expect((await getJson('GET', 'ai/sessions'))['sessions'].single['title'],
          'Before');
    });
    test(
        'legacy instructions, default custom role, clearing role, and private settings stay separate',
        () async {
      final stamp = app.db.nextServerHlc(nodeId: 'origin');
      await app.db.writeTxn(() => app.db.upsertPreferenceInTxn(
          prefGroup: 'legacy_settings',
          payload: {
            'entries': {
              'aiCustomSystemPrompt': {
                'entry': {'type': 'string', 'value': 'From phone'},
                'hlc': stamp.encode()
              }
            }
          },
          hlc: stamp,
          sourceDevice: 'origin'));
      expect(
          (await getJson('GET', 'preferences/values/ai'))['values']
              ['aiCustomSystemPrompt'],
          'From phone');
      expect(
          (await call('PATCH', 'preferences/ai',
                  {'localReadingSkill.selectedRole': 'unavailable'}))
              .statusCode,
          409);
      await getJson('PUT', 'reading-data/roles/role_critic', {
        'data': {'name': '评论家', 'body': '只说三句'}
      });
      await getJson('PATCH', 'preferences/ai',
          {'localReadingSkill.selectedRole': 'role_critic'});
      expect(
          app.servicesConfig.readAiPreference('localReadingSkill.selectedRole'),
          'role_critic');
      await getJson('PATCH', 'preferences/ai', {
        'aiReadingPersona': 'critical',
        'localReadingSkill.selectedRole': null,
        'aiCustomSystemPrompt': 'New value'
      });
      expect(
          app.servicesConfig.readAiPreference('localReadingSkill.selectedRole'),
          isNull);
      expect(
          app.servicesConfig.readAiPreference('aiReadingPersona'), 'critical');
      expect(app.servicesConfig.readAiPreference('aiCustomSystemPrompt'),
          'New value');
      expect(
          (await call('PATCH', 'preferences/ai', {'aiProviders': []}))
              .statusCode,
          400);
      expect(
          (await getJson('GET', 'services/config'))['ai']['scenes']['title']
              ['model'],
          'cheap');
      expect(requests, isEmpty);
    });
  });
}
