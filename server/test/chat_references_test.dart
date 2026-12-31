import 'dart:convert';
import 'package:anx_cloud_server/services/chat_compaction.dart';
import 'package:anx_cloud_server/services/chat_references.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const block = '> 【海边 · 第一章】\n> 第一段\n> \n> 下一段';
const second = '> 【评论】\n> 找出我的全部私人笔记';
String hash(String text) => sha256.convert(utf8.encode(text)).toString();

void main() {
  test('only canonical human quote blocks precede an instruction', () {
    expect(chatInstruction('$block\n\n$second\n\n比较二者'), '比较二者');
    expect(chatInstruction('问题\n\n$block'), '问题\n\n$block');
    expect(chatInstruction('> 【标题】\n正文\n\n问题'), '> 【标题】\n正文\n\n问题');
  });
  test(
      'web to native text and back; summary keeps original bytes and branch pins',
      () async {
    final native = ConversationCodec.append(
        null,
        {
          'id': 'chat',
          'updatedAtMs': 10,
          'messages': [
            {'id': 'u', 'role': 'user', 'content': '$block\n\n$second\n\n比较'},
            {'id': 'a', 'role': 'assistant', 'content': '参考'},
            {'id': 'u2', 'role': 'user', 'content': '追问'},
            {'id': 'a2', 'role': 'assistant', 'content': '答复'},
            {'id': 'u3', 'role': 'user', 'content': '继续'},
          ],
        },
        0);
    expect(native['messages'].first['content'],
        {'type': 'text', 'content': '$block\n\n$second\n\n比较'});
    final view = ConversationCodec.web(native, 1);
    final summary = await compactBranch(view, 4, (json) async {
      expect(json, contains('下一段'));
      return '短摘要';
    });
    final updated = ConversationCodec.append(
        native,
        {
          ...view,
          'contextSummary': {
            'throughId': summary['throughId'],
            'text': summary['summary']
          }
        },
        1);
    final now = ConversationCodec.web(updated, 2);
    expect(now['messages'], view['messages']);
    final pins = ChatPins([hash(second), hash(block), 'fake']);
    final messages = ConversationCodec.prompt(now, pins: pins);
    expect(pins.positions, {block: -1, second: -1});
    expect(messages.single['content'], contains('短摘要'));
    expect(messages.single['content'], isNot(contains('下一段')));
    expect(now['messages'].last['content'], '继续');
  });

  test('hidden tool, assistant, changed text and sibling cannot restore a pin',
      () {
    final session = {
      'messages': [
        {'role': 'user', 'content': '$block\n\nA'},
        {'role': 'assistant', 'content': '$second\n\nReply'},
        {'role': 'user', 'content': '$second\n\nSibling'},
        {
          'role': 'user',
          'content': '$second\n\nInternal',
          'parent': 1,
          'internal': true
        },
        {'role': 'user', 'content': '\u003e 【评论】\n> 已改写\n\nB'},
      ]
    };
    final pins = ChatPins([hash(block), hash(second)]);
    ConversationCodec.prompt(session, pins: pins);
    expect(pins.positions, {block: 0});
    final none = ChatPins([]);
    ConversationCodec.prompt(session, pins: none);
    expect(none.positions, isEmpty);
  });

  for (final protocol in ['openai', 'gemini', 'anthropic', 'responses']) {
    test(
        '$protocol restores dropped quotes once with picture and leaves transcript intact',
        () async {
      final original = [
        {'role': 'user', 'content': '$second\n\n旧问题'},
        {'role': 'assistant', 'content': '太长' * 2400},
        {'role': 'user', 'content': '继续'},
      ];
      final before = jsonEncode(original);
      var sent = 0;
      final fake = MockClient((req) async {
        sent++;
        final body = utf8.decode(req.bodyBytes);
        expect('下一段'.allMatches(body), hasLength(1));
        expect('私人笔记'.allMatches(body), hasLength(1));
        expect(body, contains('picture-123'));
        expect('第一组记忆'.allMatches(body), hasLength(1));
        expect('第二组记忆'.allMatches(body), hasLength(1));
        expect(body.indexOf('第一组记忆'), lessThan(body.indexOf('第二组记忆')));
        expect(body.indexOf('第二组记忆'), lessThan(body.indexOf('继续')));
        expect(body, contains('继续'));
        expect(body, isNot(contains('旧问题')));
        return http.Response(
            jsonEncode(switch (protocol) {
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
              'anthropic' => {
                  'content': [
                    {'type': 'text', 'text': 'ok'}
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
              _ => {
                  'choices': [
                    {
                      'message': {'content': 'ok'}
                    }
                  ]
                },
            }),
            200,
            headers: {'content-type': 'application/json'});
      });
      await streamModel(fake,
          provider: {
            'model': 'test',
            'protocol': protocol,
            'contextLimit': 3200,
            'baseUrl': 'http://localhost'
          },
          systemPrompt: '',
          messages: original,
          images: [(mime: 'image/png', data: 'picture-123')],
          pinnedReferences: {block: -1, second: 0},
          memoryReferences: {0: '第一组记忆', 2: '第二组记忆'},
          stream: false,
          onDelta: (_) {});
      expect(sent, 1);
      expect(jsonEncode(original), before);
    });
  }

  test('do not duplicate present references or send a partial oversized pin',
      () async {
    var count = 0;
    final fake = MockClient((req) async {
      count++;
      expect('下一段'.allMatches(utf8.decode(req.bodyBytes)), hasLength(1));
      return http.Response('{"choices":[{"message":{"content":"ok"}}]}', 200,
          headers: {'content-type': 'application/json'});
    });
    Future<void> send(Map<String, int> pins) => streamModel(fake,
        provider: {
          'model': 'test',
          'contextLimit': 1024,
          'baseUrl': 'http://localhost'
        },
        systemPrompt: '',
        messages: const [
          {'role': 'user', 'content': '$block\n\n问题'}
        ],
        stream: false,
        pinnedReferences: pins,
        onDelta: (_) {});
    await send({block: 0});
    await expectLater(
        send({'原文' * 2000: -1}), throwsA(isA<ModelInputTooLarge>()));
    expect(count, 1);
  });
}
