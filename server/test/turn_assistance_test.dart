import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_sync_core/chat_transcript.dart' show estimateChatTokens;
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
  test('redaction follows the current branch even after a summary', () {
    const messages = [
      {
        'role': 'user',
        'content': '> 【第一段】\r\n> 早期固定选文\r\n\r\n「> 昨天的原文」\n解释。',
        'selection': {'text': '> 昨天的原文'}
      },
      {'role': 'assistant', 'content': '好的。'},
      {'role': 'user', 'content': '「旁支的字」\n问问题。', 'parent': 1},
      {'role': 'assistant', 'content': '首答。', 'parent': 2},
      {'role': 'user', 'content': '分析早期固定选文的意思。', 'parent': 1},
      {
        'role': 'assistant',
        'content': '开头\n> 昨天的原文\r\n>> 早期固定选文\n旁支的字\n结尾',
        'parent': 4,
        'id': 'latest'
      },
    ];
    final pair = TurnAssistance.fromSession({
      'messages': messages,
      'activeTip': 5,
      'contextSummary': {'through': 1, 'text': '不要转发我'},
    }, 'latest', title: false)!;
    expect(pair.question, '分析 的意思。');
    expect(pair.answer, '开头 旁支的字 结尾');
  });

  test(
      'only the two visible messages can be used, no stale or interrupted completion',
      () {
    Document session(List messages) => ConversationCodec.web(
        {'id': 's', 'messages': messages, 'updatedAtMs': 100}, 1);
    final turn = TurnAssistance.fromSession(session(pair), 'a', title: true)!;
    expect(jsonDecode(turn.input),
        {'question': 'How do I read it?', 'answer': 'Choose one paragraph.'});
    TurnAssistance? ask(String text) => TurnAssistance.fromSession(
        session([
          {...first, 'content': text},
          second
        ]),
        'a',
        title: false);
    expect(ask('[A 和 B 哪个更好？]')?.question, '[A 和 B 哪个更好？]');
    expect(ask('「private selection」\n[tag]'), isNull);
    expect(ask('「private selection」'), isNull);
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
  test(
      'inline follow-ups exclude private thoughts and split tags from the visible answer',
      () {
    const raw =
        '<think><followups>hidden?</followups></think>Answer<followups>\n1. Why?\n2. Why?\n3. When?\n<script>\n</followups>';
    List<String> suggestions(String value) {
      final stream = PublicChatDeltas(captureFollowUps: true);
      for (final char in value.split('')) {
        stream.add(char);
      }
      return TurnAssistance.capturedSuggestions(stream);
    }

    expect(TurnAssistance.inlineSuggestions(raw), ['Why?', 'When?']);
    expect(suggestions(raw), ['Why?', 'When?']);
    for (final tag in ['think', 'THINK', 'think-block', 'reply', 'tool-step']) {
      final hidden = '<$tag data-x="> </$tag>"><followups>hidden?</followups>';
      expect(suggestions(hidden), isEmpty);
      expect(suggestions('$hidden</$tag>Answer<followup>Visible?</followup>'),
          ['Visible?']);
    }
    expect(suggestions('Answer<followups>broken'), isEmpty);
    expect(
        ConversationCodec.publicText({'type': 'ai', 'content': raw}), 'Answer');
    final safe = PublicChatDeltas();
    expect(safe.add('Answer<foll'), 'Answer');
    expect(safe.add('owups>Why?'), '');
    expect(safe.add('</followups>'), '');
  });
  for (final protocol in ['openai', 'responses', 'anthropic', 'gemini']) {
    http.Response completion() {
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
    }

    test('$protocol fits marked excerpts to the selected window only',
        () async {
      final pair = TurnAssistance(
          'Q-start ${'油画🦋' * 2300} q-end', 'A-start ${'绘图"\\' * 3200} a-end');
      var sent = 0;
      final mock = MockClient((request) async {
        sent++;
        final wire = utf8.decode(request.bodyBytes);
        expect(estimateChatTokens(wire), lessThanOrEqualTo(1024 - 150));
        final envelope = jsonDecode(wire);
        final user =
            (envelope['messages'] ?? envelope['input'] ?? envelope['contents'])
                .last;
        final data =
            jsonDecode(user['content'] ?? user['parts'].single['text']);
        expect(data['question'], startsWith('Q-start'));
        expect(data['question'], endsWith('q-end'));
        expect(data['answer'], startsWith('A-start'));
        expect(data['answer'], endsWith('a-end'));
        expect('omitted'.allMatches(wire), hasLength(2));
        expect(wire, isNot(contains('�')));
        return completion();
      });
      addTearDown(mock.close);
      Future<void> run(int limit) => streamModel(mock,
          provider: {
            'protocol': protocol,
            'baseUrl': 'http://localhost.invalid/v1',
            'model': 'read',
            'contextLimit': limit,
            'maxTokens': 150,
          },
          systemPrompt: TurnAssistance.titlePrompt,
          excerpt: pair.excerpt,
          messages: [
            {'role': 'user', 'content': pair.input}
          ],
          onDelta: (_) {});
      await run(1024);
      expect(sent, 1);
      await expectLater(run(151), throwsA(isA<ModelInputTooLarge>()));
      expect(sent, 1);
    });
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
        return completion();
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
        'chat route projects the actual choice, keeps scene effort, and ignores forged metadata',
        () async {
      final config = await getJson('GET', 'services/config');
      config['ai']['efforts']['chat'] = 'high';
      config['ai']['providers'].add({
        'id': 'second',
        'name': 'Second',
        'baseUrl': 'http://127.0.0.1:${upstream.port}/v1',
        'protocol': 'openai',
        'model': 'different-default',
        'models': ['picked', 'gpt-4'],
      });
      await getJson('PUT', 'services/config', config);
      final saved = await putChat({
        'serviceId': 'forged',
        'model': 'made-up',
        'modelSelection': 'explicit',
        '_service': 'forged',
        '_model': 'made-up',
        'messages': [first],
      });
      expect(saved['session']['serviceId'], isNull);
      expect(saved['session']['model'], isNull);
      final selected = {
        'sessionId': sid,
        'revision': saved['seq'],
        'providerId': 'second',
        'model': 'picked',
        'messages': [first],
      };
      final reply = await call('POST', 'ai/chat/stream', selected);
      expect(reply.body, contains('event: done'));
      expect(requests.single['model'], 'picked');
      expect(requests.single['reasoning_effort'], 'high');
      final session = (await getJson('GET', 'ai/sessions'))['sessions'].single;
      expect(session['serviceId'], 'second');
      expect(session['model'], 'picked');
      expect(session['modelSelection'], 'explicit');
      final currentConfig = await getJson('GET', 'services/config');
      final endpoint = currentConfig['ai']['providers'].last['endpointTag'];
      expect(endpoint, matches(RegExp(r'^[a-f0-9]{64}$')));
      expect(session['modelEndpoint'], '$endpoint:openai');
      expect(session['messages'].last['model'], 'picked');
      expect(jsonEncode(session), isNot(contains('127.0.0.1')));
      final native = app.db.getAiHistoryBundle()['conversations'].single;
      expect(native['serviceId'], 'second');
      expect(native['model'], 'picked');
      expect(native, isNot(contains('modelEndpoint')));
      expect(native, isNot(contains('_webMeta')));
      expect(native['modelChoice'], {
        'id': 'second',
        'model': 'picked',
        'mode': 'explicit',
        'endpoint': '$endpoint:openai',
      });
      final renamed = await putChat({
        ...session,
        'serviceId': 'site',
        'model': 'cheap',
        'modelSelection': 'scene',
        'customTitle': 'kept',
      });
      expect(renamed['session']['serviceId'], 'second');
      expect(renamed['session']['model'], 'picked');
      expect(renamed['session']['modelSelection'], 'explicit');
      expect(renamed['session']['modelEndpoint'], '$endpoint:openai');
      final next = await putChat({
        ...renamed['session'],
        'messages': [
          ...renamed['session']['messages'],
          {'id': 'second', 'role': 'user', 'content': 'One more'}
        ]
      });
      expect(next['session']['modelSelection'], 'explicit');
      final followed = await call('POST', 'ai/chat/stream', {
        'sessionId': sid,
        'revision': next['seq'],
        'messages': [first],
      });
      expect(followed.body, contains('event: done'));
      expect(requests.last['model'], 'expensive');
      expect(requests.last['reasoning_effort'], 'high');
      final current = (await getJson('GET', 'ai/sessions'))['sessions'].single;
      expect(current['serviceId'], 'site');
      expect(current['model'], 'expensive');
      expect(current['modelSelection'], 'scene');
      expect(current, isNot(contains('modelEndpoint')));
      final retry = await call('POST', 'ai/chat/stream', {
        ...selected,
        'revision': current['revision'],
        'retryMessageId': current['messages'].last['id'],
        'model': 'gpt-4'
      });
      expect(retry.body, contains('event: done'));
      expect(requests.last['model'], 'gpt-4');
      expect(requests.last['reasoning_effort'], isNull);
    });

    test('chat route rejects a changed destination before any upstream call',
        () async {
      final saved = await putChat({
        'messages': [first]
      });
      final url = 'http://127.0.0.1:${upstream.port}/v1';
      for (final wrong in [
        ['site', 'suggest', url, 'openai'],
        ['site', 'cheap', url, 'responses'],
        ['site', 'cheap', 'http://127.0.0.1:1/v1', 'openai'],
        ['other', 'cheap', url, 'openai'],
      ]) {
        final response = await call('POST', 'ai/chat/stream', {
          'sessionId': sid,
          'revision': saved['seq'],
          'providerId': 'site',
          'model': 'cheap',
          'chatTarget': jsonEncode(wrong),
          'messages': [first],
        });
        expect(response.statusCode, 409);
        expect(response.body, contains('chat_model_changed'));
      }
      expect(requests, isEmpty);
    });

    test('an image alone requires explicit send and a stored, valid image',
        () async {
      for (final upload in [null, 'not-an-image']) {
        final response = await call('PUT', 'ai/sessions/$sid', {
          'messages': [
            {...first, 'content': ' ', 'upload': upload}
          ]
        });
        expect(response.statusCode, 400);
      }
      final saved = await putChat({
        'messages': [
          {...first, 'content': '', 'upload': image}
        ]
      });
      expect(saved['session']['messages'].single['content'], '已附图片');
      expect(jsonEncode(saved), isNot(contains(image)));
      final turn = {
        'sessionId': sid,
        'revision': saved['seq'],
        'messages': [
          {'role': 'user', 'content': ''}
        ],
        'sendImage': true,
      };
      for (final bad in [
        {...turn, 'sendImage': false},
        {...turn, 'revision': 0},
        {...turn, 'sessionId': ''}
      ]) {
        expect((await call('POST', 'ai/chat/stream', bad)).statusCode, 400);
      }
      final plain = await getJson('PUT', 'ai/sessions/plain', {
        'messages': [first],
      });
      final missing = await call('POST', 'ai/chat/stream', {
        ...turn,
        'sessionId': 'plain',
        'revision': plain['seq'],
      });
      expect(missing.statusCode, 409);
      expect(requests, isEmpty);
      final reply = await call('POST', 'ai/chat/stream', turn);
      expect(reply.statusCode, 200);
      expect(reply.body, contains('event: done'));
      expect(image.allMatches(jsonEncode(requests.single)), hasLength(1));
      expect(requests.single['model'], 'expensive');
    });
    test('a text-only model override rejects images without rerouting',
        () async {
      final config = await getJson('GET', 'services/config');
      config['ai']['providers'].single['models'].add('gpt-3.5-turbo');
      await getJson('PUT', 'services/config', config);
      final saved = await putChat({
        'messages': [
          {...first, 'upload': image}
        ]
      });
      final reply = await call('POST', 'ai/chat/stream', {
        'sessionId': sid,
        'revision': saved['seq'],
        'messages': [first],
        'model': 'gpt-3.5-turbo',
        'sendImage': true,
      });
      expect(reply.statusCode, 400, reason: reply.body);
      expect(reply.body, contains('image_unsupported'));
      expect(requests, isEmpty);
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
      expect((await retry(s['seq'], 'q')).statusCode, 409);
      expect((await retry(s['seq'], 'missing')).statusCode, 409);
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
      final earlier = await retry(session['revision'], 'a', picture: true);
      expect(earlier.body, contains('event: done'));
      expect(requests, hasLength(2));
      final input = jsonEncode(requests.last);
      expect(input, contains('How do I read it?'));
      expect(input, contains(image));
      for (final text in [
        'This later branch',
        'Other branch',
        'Choose one paragraph'
      ]) {
        expect(input, isNot(contains(text)));
      }
      final branched = (await getJson('GET', 'ai/sessions'))['sessions'].single;
      expect(branched['messages'].last['parent'], 0);
      expect(branched['leaves'], [3, 4, 5]);
      expect(branched['activeTip'], 5);
      expect(branched['messages'][3]['content'], 'Other branch');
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

    test(
        'historical edit and independent clone retain the original branch, image and citation',
        () async {
      final saved = await putChat({
        'bookKey': 'md5:00000000000000000000000000000001',
        'messages': [
          {...first, 'upload': image},
          {
            ...second,
            'citations': [
              {'index': 1, 'excerpt': 'source A'}
            ]
          },
          {'id': 'q2', 'role': 'user', 'content': 'Old follow-up'},
          {'id': 'a2', 'role': 'assistant', 'content': 'Old conclusion'},
        ]
      });
      final edited = (await putChat({
        ...saved['session'],
        'editMessageId': 'q',
        'continueFrom': 3,
        'messages': [
          ...saved['session']['messages'],
          {
            'id': 'q3',
            'role': 'user',
            'content': 'Edited question',
            'reuseImageOf': 'q'
          }
        ]
      }))['session'];
      expect(edited['activeTip'], 4);
      expect(edited['messages'].last['parent'], -1);
      expect(edited['messages'].last['images'], hasLength(1));
      expect(ConversationCodec.prompt(edited).single['content'],
          startsWith('Edited question'));
      final other = await call('PUT', 'ai/sessions/$sid', {
        ...edited,
        'editMessageId': 'q2',
        'continueFrom': 4,
        'messages': [
          ...edited['messages'],
          {'id': 'q4', 'role': 'user', 'content': 'Wrong branch'}
        ],
      });
      expect(other.statusCode, 409);
      final selected = (await putChat({...edited, 'activeTip': 3}))['session'];
      expect(selected['activeTip'], 3);
      final invalid = await call('POST', 'ai/sessions/$sid/clone',
          {'revision': selected['revision'], 'tip': 1});
      expect(invalid.statusCode, 409);
      expect(
          (await call('POST', 'ai/sessions/$sid/clone',
                  {'revision': edited['revision'], 'tip': 4}))
              .statusCode,
          409);
      final result = await getJson('POST', 'ai/sessions/$sid/clone', {
        'revision': selected['revision'],
        'tip': 3,
        'grants': ['web_search'],
        'messages': [],
      });
      final copy = result['session'];
      expect(result['tip'], 3);
      expect(copy['activeTip'], 3);
      expect(copy['id'], isNot(sid));
      expect(copy['bookKey'], selected['bookKey']);
      expect(copy['leaves'], [3, 4]);
      expect(copy['messages'][1]['citations'].single['excerpt'], 'source A');
      expect(copy, isNot(contains('grants')));
      expect(jsonEncode(copy), isNot(contains(image)));
      final preview = copy['messages'].last['images'].single;
      expect(preview['sessionId'], copy['id']);
      expect(preview['revision'], copy['revision']);
      final path = Uri(path: 'ai/attachment', queryParameters: {
        for (final e in (preview as Map).entries) e.key: e.value.toString()
      });
      expect(
          (await call('GET', path.toString())).bodyBytes, base64Decode(image));
      final renamed = (await getJson('PUT', 'ai/sessions/${copy['id']}',
          {...copy, 'customTitle': 'new name'}))['session'];
      expect(renamed['customTitle'], 'new name');
      expect(
          (await call('DELETE',
                  'ai/sessions/${copy['id']}?revision=${renamed['revision']}'))
              .statusCode,
          200);
      expect(
          (await getJson('GET', 'ai/sessions'))['sessions'].single, selected);
      final retained = (await getJson('POST', 'ai/sessions/$sid/clone',
          {'revision': selected['revision'], 'tip': 4}))['session'];
      expect(retained['activeTip'], 4);
      expect(retained['id'], isNot(copy['id']));
      expect(
          (await call('DELETE',
                  'ai/sessions/$sid?revision=${selected['revision']}'))
              .statusCode,
          200);
      final surviving =
          (await getJson('GET', 'ai/sessions'))['sessions'].single;
      expect(surviving, retained);
      final attachment = surviving['messages'].last['images'].single as Map;
      final retainedPath = Uri(path: 'ai/attachment', queryParameters: {
        for (final e in attachment.entries) e.key: e.value.toString()
      });
      expect((await call('GET', retainedPath.toString())).bodyBytes,
          base64Decode(image));
      expect(requests, isEmpty);
    });

    test(
        'checking a disconnected turn while writing never starts a second request',
        () async {
      final saved = await putChat({
        'messages': [first]
      });
      waiting = Completer<void>();
      release = Completer<void>();
      final body = {
        'sessionId': sid,
        'revision': saved['seq'],
        'messages': [first]
      };
      final pending = call('POST', 'ai/chat/stream', body);
      await waiting!.future.timeout(const Duration(seconds: 5));
      final reading = (await getJson('GET', 'ai/sessions'))['sessions'].single;
      expect(reading['replying'], true);
      expect((await call('POST', 'ai/chat/stream', body)).statusCode, 409);
      expect(
          (await call('POST', 'ai/sessions/$sid/clone',
                  {'revision': saved['seq'], 'tip': 0}))
              .statusCode,
          409);
      expect((await call('PUT', 'ai/sessions/$sid', reading)).statusCode, 409);
      expect(requests, hasLength(1));
      release!.complete();
      final response = await pending;
      final finished = (await getJson('GET', 'ai/sessions'))['sessions'].single;
      expect(finished['replying'], isNull);
      expect(finished['messages'], hasLength(2));
      expect(response.body, contains(finished['messages'].last['id']));
      expect((await call('POST', 'ai/chat/stream', body)).statusCode, 409);
      expect(requests, hasLength(1));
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
    test('only current grants determine which proposal tools are available',
        () async {
      final path = [
        {'role': 'user', 'id': 'a1', 'content': '请帮我整理会话，给两个方案。'},
        {'role': 'assistant', 'id': 'a2', 'content': '请先创建一个角色，可选两种方案。'},
        {'role': 'user', 'id': 'a3', 'content': '第二种方案会改掉标签吗？'},
        {'role': 'assistant', 'id': 'a4', 'content': '请修改角色。'},
      ];
      for (final (label, grants, question) in [
        ('granted', ['manage_chats', 'companion_catalog'], '就按第二种方案修改'),
        ('revoked', ['companion_catalog'], '请整理本会话'),
        ('new-topic', ['manage_chats', 'companion_catalog'], '如何阅读一本小说？'),
        ('quote', ['manage_chats', 'companion_catalog'], '解释「请整理会话」是什么意思'),
        ('disabled', <String>[], '请帮我重新命名这次会话。'),
      ]) {
        final q = {'id': 'a5', 'role': 'user', 'content': question};
        final saved = await getJson('PUT', 'ai/sessions/$label', {
          'messages': [...path, q]
        });
        final reply = await call('POST', 'ai/chat/stream', {
          'sessionId': label,
          'revision': saved['seq'],
          'messages': [q],
          'grants': grants
        });
        expect(reply.body, contains('event: done'), reason: label);
        final tools = requests.last['tools'] as List? ?? const [];
        expect(tools.map((m) => m['function']['name']), unorderedEquals(grants),
            reason: label);
        expect(reply.body, isNot(contains('proposals')));
      }
    });

    test(
        'older explicit requests retain their original allowances and see both ends',
        () async {
      final question = '开头${'问' * 1000}末尾只讨论绘画';
      final answer = '说明${'答' * 2200}末尾保留法语术语';
      final saved = await putChat({
        'messages': [
          {...first, 'content': '「private one」\n「private two」\n$question'},
          {...second, 'content': '<think>private thoughts</think>$answer'},
        ]
      });
      final response =
          await getJson('POST', 'ai/turn-assistance', aux(saved['seq']));
      expect(response['unavailable'], isEmpty);
      expect(requests, hasLength(2));
      for (final request in requests) {
        final pair = jsonDecode(request['messages'].last['content']);
        final title = request['model'] == 'cheap';
        expect(pair['question'].runes.length, title ? 200 : 360);
        expect(pair['answer'].runes.length, title ? 240 : 960);
        expect(pair['question'], endsWith('末尾只讨论绘画'));
        expect(pair['answer'], endsWith('末尾保留法语术语'));
        expect(pair['answer'], contains('omitted'));
        expect(jsonEncode(request), isNot(contains('private')));
      }
    });

    test('title and follow-up omit both saved references and nested selections',
        () async {
      const mixed = '> 【private note】\n> private reference\n\n'
          '> 【private chat】\n> private answer\n\n'
          '「private start「nested quotation」\nprivate end」\nHow do I read it?';
      final saved = await putChat({
        'messages': [
          {...first, 'content': mixed},
          second,
        ]
      });
      final response =
          await getJson('POST', 'ai/turn-assistance', aux(saved['seq']));
      expect(response['unavailable'], isEmpty);
      expect(requests.map((r) => r['model']),
          unorderedEquals(['cheap', 'suggest']));
      for (final request in requests) {
        expect(jsonDecode(request['messages'].last['content']), {
          'question': 'How do I read it?',
          'answer': 'Choose one paragraph.',
        });
        expect(jsonEncode(request), isNot(contains('private')));
      }
    });

    test(
        'a pending rename takes priority over an automatic title but allows suggestions',
        () async {
      final saved = await putChat();
      final payload = jsonDecode(app.db.db.select(
          'SELECT payload_json FROM ai_sessions WHERE session_id=?',
          [sid]).single['payload_json']);
      final answer =
          (payload['_webMeta'] as List).singleWhere((m) => m['id'] == 'a');
      answer['proposals'] = [
        {
          'sessionId': sid,
          'tool': 'manage_chats',
          'state': 'pending',
          'args': {'title': '我想用的名字'}
        }
      ];
      app.db.db.execute(
          'UPDATE ai_sessions SET payload_json=? WHERE session_id=?',
          [jsonEncode(payload), sid]);
      final result =
          await getJson('POST', 'ai/turn-assistance', aux(saved['seq']));
      expect(result['revision'], saved['seq']);
      expect(result['unavailable'], isEmpty);
      expect(result['suggestions'], isNotEmpty);
      expect(requests.map((r) => r['model']), ['suggest']);
      expect((await getJson('GET', 'ai/sessions'))['sessions'].single['title'],
          'Before');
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
        expect(response['reasons'],
            {'title': 'settings_changed', 'followUp': 'settings_changed'});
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
