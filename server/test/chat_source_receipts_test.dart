import 'dart:convert';

import 'package:anx_cloud_server/services/chat_compaction.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/tool_receipts.dart';
import 'package:test/test.dart';

void main() {
  const name = 'search_chat_messages';
  const position = {
    'sessionId': 'original-session',
    'bookKey': 'source-book',
    'revision': 15,
    'archived': true,
    'title': '查阅旧问题',
    'messageId': 'reply-2',
    'answerId': 'reply-2',
    'role': 'assistant',
    'turn': 3,
    'version': 2,
    'start': 2,
    'end': 4,
  };
  final result = {
    'items': [
      for (final offset in [2, 14])
        {
          ...position,
          'start': offset,
          'end': offset + 2,
          'pre': 'PRIVATE',
          'match': 'PRIVATE',
          'post': 'PRIVATE',
          'text': 'PRIVATE',
          'hidden': 'PRIVATE'
        },
      {
        'sessionId': 'global-session',
        'messageId': 'question-1',
        'role': 'user',
        'title': '另一会话',
        'version': 1,
        'turn': 1,
        'text': 'PRIVATE',
        'textOffset': 2,
        'nextTextOffset': 8,
        'textComplete': false,
      }
    ],
    'nextOffset': 3,
    'complete': false,
    'unreadableSessions': 1,
    'total': 8,
    'raw': 'PRIVATE',
    'query': 'PRIVATE',
  };
  final receipt = toolReceipt(name, 'success', result);

  test(
      'chat receipts distinguish occurrences and preserve addresses after a restart',
      () {
    expect(receipt['name'], name);
    expect(receipt['details'], [
      {'kind': 'chat', ...position},
      {'kind': 'chat', ...position, 'start': 14, 'end': 16},
      {
        'kind': 'chat',
        'sessionId': 'global-session',
        'messageId': 'question-1',
        'role': 'user',
        'title': '另一会话',
        'version': 1,
        'turn': 1,
        'textOffset': 2,
        'nextTextOffset': 8,
        'textComplete': false,
      }
    ]);
    expect(receipt['returned'], 3);
    expect(receipt['unreadableSessions'], 1);
    expect(receipt['nextOffset'], 3);
    expect(jsonEncode(receipt), isNot(contains('PRIVATE')));
    final saved = ConversationCodec.append(
        null,
        {
          'id': 'reading',
          'updatedAtMs': 100,
          'messages': [
            {'id': 'q', 'role': 'user', 'content': '我的问题'},
            {'id': 'a', 'role': 'assistant', 'content': '公开回答'},
          ],
          '_toolSteps': [receipt]
        },
        0);
    final copy = ConversationCodec.web(jsonDecode(jsonEncode(saved)), 1);
    expect(copy['messages'].last['toolSteps'], [receipt]);
    expect(ConversationCodec.searchableText(saved), ['我的问题', '公开回答']);
    expect(jsonEncode(ConversationCodec.prompt(copy)),
        isNot(contains('original-session')));
    final clone = ConversationCodec.clone(saved, 1, 'cloned', 1, 200);
    expect(ConversationCodec.web(clone, 2)['messages'].last['toolSteps'],
        [receipt]);
    final session = {
      'messages': [
        ...copy['messages'],
        {'id': 'next', 'role': 'user', 'content': '续问', 'parent': 1}
      ]
    };
    final prompt = ConversationCodec.prompt(session, tip: 2);
    expect(
        applyWorkingHandoff(session, 2, prompt,
            ttl: 2, budget: 8000, overhead: 20)?['used'],
        true);
    expect(prompt.last['content'], contains(name));
    for (final value in [
      'original-session',
      'source-book',
      'reply-2',
      '查阅旧问题',
      'nextTextOffset',
      'PRIVATE'
    ]) {
      expect(prompt.last['content'], isNot(contains(value)));
    }
  });

  test(
      'metadata, failures, inline native output and malformed saved rows cannot add chat links',
      () {
    expect(toolReceipt('search_chat_metadata', 'success', result)['details'],
        isNull);
    for (final state in ['failed', 'skipped', 'pending']) {
      expect(toolReceipt(name, state, result)['details'], isNull);
    }
    final encoded = Uri.encodeComponent(base64Encode(utf8
        .encode(jsonEncode({'name': name, 'status': 'ok', 'data': result}))));
    final native = messageToolReceipts({
      'type': 'ai',
      'reasoningContent':
          "<tool-step name='$name' status='success' output_b64='$encoded'/>"
    }, null, allowLegacy: true);
    expect(native.single['details'], isNull);
    final reopened = messageToolReceipts({
      'type': 'ai'
    }, [
      {
        ...receipt,
        'details': [
          for (final override in [
            {'kind': 'note'},
            {'sessionId': 'sk-PRIVATE'},
            {'answerId': 'different'},
            {'messageId': ''},
            {'messageId': 'bad\nid'},
            {'role': 'tool'},
            {'start': -1},
            {'start': 3, 'end': 3},
            {'end': null},
            {'start': '0'},
          ])
            {'kind': 'chat', ...position, ...override},
          {
            'kind': 'chat',
            ...position,
            'title': 'token=PRIVATE',
            'text': 'PRIVATE',
            'excerpt': 'PRIVATE'
          },
        ]
      }
    ], allowLegacy: false);
    expect(reopened.single['details'].single,
        {'kind': 'chat', ...position, 'title': '未命名会话'});
    expect(jsonEncode(reopened), isNot(contains('PRIVATE')));
  });
}
