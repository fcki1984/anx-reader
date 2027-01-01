import 'package:anx_cloud_server/services/conversation_search.dart';
import 'package:test/test.dart';

void main() {
  final session = <String, dynamic>{
    'id': 'chat',
    'updatedAt': 1,
    'activeTip': 5,
    'customTags': ['MyTag'],
    'messageParents': {'5': 0},
    'messages': [
      {
        'type': 'human',
        'content': {'type': 'text', 'content': 'Question'}
      },
      {'type': 'tool', 'content': 'private tool output'},
      {
        'type': 'ai',
        'content': '<think>private thought</think>🍐2026 and 2026',
        'reasoningContent': 'private reasoning'
      },
      {
        'type': 'human',
        'content': {'type': 'text', 'content': 'What next?'}
      },
      {'type': 'ai', 'content': 'Follow up 2026'},
      {'type': 'ai', 'content': 'Newest 2026 answer'},
    ],
    '_webMeta': [
      {'id': 'q'},
      null,
      {
        'id': 'a',
        'citations': [
          {'excerpt': 'private context'}
        ]
      },
      null,
      null,
      {'id': 'b'}
    ],
    'contextSummary': {'throughId': 'a', 'text': 'private summary'},
  };

  test(
      'each visible occurrence uses the actual message, branch, version and UTF16 offsets',
      () {
    final hits = conversationHits(session, '2026').toList();
    expect(hits.map((m) => m['messageId']), ['a', 'a', 'chat_4', 'b']);
    expect(hits.map((m) => m['answerId']), ['a', 'a', 'chat_4', 'b']);
    expect(hits.map((m) => m['turn']), [1, 1, 2, 1]);
    expect(hits.map((m) => m['version']), [1, 1, 1, 2]);
    expect(hits.map((m) => m['start']), [2, 11, 10, 7]);
    expect(hits.last['pre'], 'Newest ');
    expect(hits.last['post'], ' answer');
    expect(conversationHits(session, 'private'), isEmpty);
    expect(conversationHits(session, '2026 newest').map((m) => m['messageId']),
        ['b', 'b']);
    expect(conversationHits(session, 'Follow newest'), isEmpty);
    expect(conversationHits(session, 'tag').single['messageId'], isNull);
    expect(
        conversationHits(session, 'title', title: 'Title').single['messageId'],
        isNull);
    expect(conversationHits(session, 'question').single['answerId'], isNull);
  });

  test('legacy rows keep original IDs, hide system and exclude image data', () {
    final row = <String, dynamic>{
      'id': 's',
      'updatedAtMs': 1,
      'messages': [
        {'role': 'system', 'content': 'hidden'},
        {'id': 'old', 'role': 'user', 'content': 'find Me'},
      ]
    };
    expect(conversationHits(row, 'me').single['messageId'], 'old');
    expect(conversationHits(row, 'hidden'), isEmpty);
    final image = <String, dynamic>{
      'id': 'img',
      'updatedAt': 1,
      'messages': [
        {
          'type': 'human',
          'content': {
            'type': 'multi_modal',
            'parts': [
              {'type': 'image', 'data': 'hidden'},
              {'type': 'text', 'content': 'ordinary question'}
            ]
          }
        }
      ]
    };
    expect(conversationHits(image, 'hidden'), isEmpty);
    expect(conversationHits(image, 'ordinary').single['messageId'], 'img_0');
  });

  test(
      'unaddressable transcripts keep public metadata but never stale locations',
      () {
    for (final issue in <Map<String, dynamic>>[
      {
        'messageParents': {'5': 10}
      },
      {
        'messageParents': {'5': 'invalid'}
      },
      {
        '_webMeta': [
          {'id': 'same'},
          null,
          {'id': 'same'}
        ]
      },
      {
        '_webMeta': [
          {'id': '   '}
        ]
      },
    ]) {
      final broken = {...session, ...issue};
      expect(
          conversationHits(broken, '2026', title: '2026').single['messageId'],
          isNull);
      expect(conversationHits(broken, 'question'), isEmpty);
      expect(conversationHits(broken, 'MyTag').single['messageId'], isNull);
    }
  });

  test('an unreadable legacy record can match only its public title', () {
    expect(
        conversationHits({}, 'old', title: 'old').single['messageId'], isNull);
    expect(conversationHits({'messages': 'hidden'}, 'hidden', title: 'old'),
        isEmpty);
  });
}
