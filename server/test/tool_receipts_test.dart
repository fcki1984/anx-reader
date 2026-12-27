import 'dart:convert';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/tool_receipts.dart';
import 'package:test/test.dart';

void main() {
  test('split provider markup stays out of live chat deltas', () {
    for (final tag in ['<think>', '<tool-step ', '<think-block ', '<reply ']) {
      final stream = PublicChatDeltas();
      final chunks = '1 < 3 and <b>bold</b> ${tag}PRIVATE'.split('');
      expect(chunks.map(stream.add).join(), '1 < 3 and <b>bold</b> ');
    }
  });
  const request = {
    'id': 's',
    'updatedAtMs': 100,
    'messages': [
      {'id': 'u', 'role': 'user', 'content': 'question'},
      {
        'id': 'a',
        'role': 'assistant',
        'content': 'answer',
        'quotedSelection': true,
        'toolSteps': [
          {'name': 'calculator', 'status': 'success'}
        ]
      },
    ],
  };
  final receipt = toolReceipt('calculator', 'success',
      {'expression': '752+159', 'result': 911, 'input': 'PRIVATE'});
  test('browser fields and model markup cannot fake actual receipts', () {
    final view =
        ConversationCodec.web(ConversationCodec.append(null, request, 0), 1);
    expect(view['messages'][1]['toolSteps'], isNull);
    expect(view['messages'][1]['quotedSelection'], isNull);
    final raw = ConversationCodec.append(
        null,
        {
          ...request,
          'messages': [
            (request['messages'] as List).first,
            {
              'id': 'a',
              'role': 'assistant',
              'content':
                  "<think><tool-step name='calculator' status='success'/></think>answer"
            }
          ]
        },
        0);
    final answer = ConversationCodec.web(raw, 1)['messages'][1];
    expect(answer['toolSteps'], isNull);
    expect(answer['content'], 'answer');
  });
  test(
      'stored receipts stay on the original branch and out of search and prompts',
      () {
    final saved = ConversationCodec.append(
        null,
        {
          ...request,
          '_toolSteps': [receipt],
          '_quotedSelection': true
        },
        0);
    final view = ConversationCodec.web(saved, 1);
    expect(view['messages'][1]['toolSteps'], [receipt]);
    expect(view['messages'][1]['quotedSelection'], isTrue);
    expect(jsonEncode(view), isNot(contains('PRIVATE')));
    view['messages'][1]['toolSteps'] = [
      {'name': 'other', 'status': 'failed'}
    ];
    final renamed =
        ConversationCodec.append(saved, {...view, 'customTitle': 'revised'}, 1);
    final second = ConversationCodec.web(renamed, 2);
    expect(second['messages'][1]['toolSteps'], [receipt]);
    final fork = ConversationCodec.append(
        renamed,
        {
          ...second,
          '_retry': 'a',
          'messages': [
            ...second['messages'],
            {'id': 'other', 'role': 'assistant', 'content': 'replacement'}
          ]
        },
        2);
    final finalView = ConversationCodec.web(fork, 3);
    expect(finalView['messages'][1]['toolSteps'], [receipt]);
    expect(finalView['messages'][2]['toolSteps'], isNull);
    expect(finalView['messages'][2]['quotedSelection'], isNull);
    expect(ConversationCodec.searchableText(fork),
        ['question', 'answer', 'replacement']);
    expect(jsonEncode(ConversationCodec.prompt(finalView, tip: 1)),
        isNot(contains('752')));
    expect(jsonEncode(ConversationCodec.prompt(finalView, tip: 2)),
        isNot(contains('752')));
  });

  for (final legacy in [true, false]) {
    test(
        'native receipts survive a title edit without exposing raw output, legacy=$legacy',
        () {
      final output = Uri.encodeComponent(base64Encode(utf8.encode(jsonEncode({
        'name': 'notes_search',
        'status': 'ok',
        'data': {
          'results': ['PRIVATE'],
          'total': 5,
          'covered': 1,
          'complete': false
        }
      }))));
      final markup =
          "PRIVATE<tool-step name='notes_search' status='success' input='PRIVATE' output_b64='$output'/><tool-step name='PRIVATE' status='failed' output_b64='%%%' error='PRIVATE'/>";
      final raw = <String, dynamic>{
        'id': 'native',
        'updatedAt': 100,
        'messages': [
          {
            'type': 'human',
            'content': {'type': 'text', 'content': 'question'}
          },
          {
            'type': 'ai',
            'content': legacy ? '<think>$markup</think>answer' : 'answer',
            if (!legacy) 'reasoningContent': markup
          },
        ]
      };
      final view = ConversationCodec.web(raw, 1);
      expect(jsonEncode(view), isNot(contains('PRIVATE')));
      final expected = [
        {
          'name': 'notes_search',
          'status': 'success',
          'returned': 1,
          'total': 5,
          'covered': 1,
          'complete': false
        },
        {'name': 'other', 'status': 'failed'}
      ];
      expect(view['messages'][1]['toolSteps'], expected);
      expect(ConversationCodec.searchableText(raw), ['question', 'answer']);
      final renamed =
          ConversationCodec.append(raw, {...view, 'customTitle': 'updated'}, 1);
      expect(ConversationCodec.web(renamed, 2)['messages'][1]['toolSteps'],
          expected);
      expect(renamed['messages'], raw['messages']);
    });
  }
  test('only allowed fields and bounded numbers survive an imported summary',
      () {
    final steps = messageToolReceipts({
      'type': 'ai'
    }, [
      {
        'name': 'calculator',
        'status': 'success',
        'expression': 'PRIVATE',
        'result': 1,
        'query': 'PRIVATE',
        'returned': -1,
        'complete': 'PRIVATE',
        'offset': 999999999999
      }
    ], allowLegacy: false);
    expect(steps, [
      {'name': 'calculator', 'status': 'success'}
    ]);
  });
}
