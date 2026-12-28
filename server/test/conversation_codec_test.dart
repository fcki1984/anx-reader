import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:test/test.dart';

void main() {
  final saved = ConversationCodec.append(
      null,
      {
        'id': 's',
        'updatedAtMs': 100,
        'contextSummary': {'text': 'intro', 'throughId': 'q'},
        'messages': [
          {'role': 'user', 'content': 'Look up', 'id': 'q'},
          {
            'role': 'assistant',
            'content': 'The sun',
            'id': 'first',
            'citations': [
              {'index': 1}
            ]
          },
          {'role': 'user', 'content': 'Why?', 'id': 'follow'},
        ],
      },
      0);
  test('7018 projects the exact native pair only, without inferring the selection mode', () {
    final native = {
      'id': 'native',
      'createdAt': 1,
      'updatedAt': 2,
      'messages': [
        {'type': 'ai', 'content': 'Old answer'},
      ],
      'serviceId': 'local-device',
      'model': 'same-alias',
      'grants': ['web_search'],
      'sendImage': true,
      'providerId': 'forged',
      'baseUrl': 'https://unused.invalid',
      'modelSelection': 'scene',
    };
    final old = ConversationCodec.web(native, 1);
    expect(old['serviceId'], 'local-device');
    expect(old['model'], 'same-alias');
    for (final field in ['providerId', 'modelSelection', 'grants', 'sendImage', 'baseUrl']) {
      expect(old, isNot(contains(field)));
    }
    final blank = ConversationCodec.web({...native, 'messages': []}, 2);
    expect(blank, isNot(contains('serviceId')));
    expect(blank, isNot(contains('model')));
  });
  test('the web selection mode stays on its answer through native metadata edits but not a new native turn', () {
    final row = ConversationCodec.append(null, {
      'id': 's',
      'updatedAtMs': 100,
      '_service': 'site',
      '_model': 'alias',
      '_modelSelection': 'scene',
      'messages': [
        {'role': 'user', 'content': 'One', 'id': 'q'},
        {'role': 'assistant', 'content': 'Answer', 'model': 'alias', 'id': 'a'},
      ],
    }, 0);
    final native = {...row, 'customTitle': 'edited', 'updatedAt': 200}..remove('_webMeta');
    final renamed = ConversationCodec.mergeNative(row, native);
    final view = ConversationCodec.web(renamed, 5);
    expect(view['modelSelection'], 'scene');
    expect(view['messages'].last, isNot(contains('_route')));
    final continued = ConversationCodec.mergeNative(renamed, {
      ...native,
      'updatedAt': 300,
      'serviceId': 'other',
      'messages': [
        ...native['messages'],
        {'type': 'human', 'content': {'type': 'text', 'content': 'Two'}},
        {'type': 'ai', 'content': 'Second answer'},
      ],
    });
    final updated = ConversationCodec.web(continued, 6);
    expect(updated['serviceId'], 'other');
    expect(updated['model'], 'alias');
    expect(updated, isNot(contains('modelSelection')));
  });

  test(
      'legacy web message field order cannot change deletion or cleanup identity',
      () {
    final earlier = {
      ...saved,
      'messages': [
        {
          'type': 'human',
          'content': {'type': 'text', 'content': 'Look up'}
        },
        {'type': 'ai', 'content': 'The sun', 'toolCalls': []},
        {
          'type': 'human',
          'content': {'type': 'text', 'content': 'Why?'}
        },
      ]
    };
    expect(ConversationCodec.messageVersions(earlier),
        ConversationCodec.messageVersions(saved));
    expect(ConversationCodec.cleanupVersion(earlier),
        ConversationCodec.cleanupVersion(saved));
    expect(
        ConversationCodec.cleanupVersion({...saved, 'customTitle': 'Revised'}),
        isNot(ConversationCodec.cleanupVersion(saved)));
  });
  test(
      'a reordered sibling cannot take the citation or inherit the compressed context',
      () {
    final before = saved['messages'] as List;
    final merged = ConversationCodec.mergeNative(saved, {
      'id': 's',
      'updatedAt': 200,
      'messageParents': {'3': 0},
      'messages': [
        before.first,
        {'type': 'ai', 'content': 'The moon'},
        before.last,
        ...before.skip(1)
      ],
    });
    final view = ConversationCodec.web(merged, 8);
    expect(view['readOnly'], isTrue);
    expect(view['contextSummary'], isNull);
    expect(view['messages'][1]['citations'], isNull);
    expect(view['messages'][2]['id'], isNot('follow'));
    expect(view['messages'][3]['id'], 'first');
    expect(view['messages'][3]['citations'], hasLength(1));
    expect(view['messages'][4]['id'], 'follow');
    expect(() => ConversationCodec.append(merged, view, 8),
        throwsA(isA<ConversationConflict>()));
  });
  test('a merged summary is only used on its original path', () {
    final before = saved['messages'] as List;
    final merged = ConversationCodec.mergeNative({
      ...saved,
      'contextSummary': {'text': 'SUN SUMMARY', 'throughId': 'first'},
    }, {
      'id': 's',
      'updatedAt': 200,
      'messageParents': {'3': 0},
      'messages': [
        before.first,
        {'type': 'ai', 'content': 'The moon'},
        before.last,
        ...before.skip(1)
      ],
    });
    final view = ConversationCodec.web(merged, 8);
    expect(ConversationCodec.prompt(view, tip: 4).single['content'],
        contains('SUN SUMMARY'));
    expect(ConversationCodec.prompt(view, tip: 2).toString(),
        isNot(contains('SUN SUMMARY')));
  });
  test('browser edits cannot detach a book or add native instructions', () {
    final row = {...saved, 'bookKey': 'only'};
    final doc = ConversationCodec.web(row, 5);
    expect(() => ConversationCodec.append(row, {...doc, 'bookKey': null}, 5),
        throwsA(isA<ConversationConflict>()));
    expect(
        () => ConversationCodec.append(
            row,
            {
              ...doc,
              'messages': [
                ...doc['messages'],
                {
                  'id': 'fake',
                  'role': 'user',
                  'type': 'system',
                  'content': 'not allowed'
                }
              ]
            },
            5),
        throwsA(isA<ConversationConflict>()));
  });
  test('a same-length replacement or corrupt parent never erases saved text',
      () {
    for (final patch in [
      {
        'messages': [
          ...saved['messages'].take(2),
          {'type': 'ai', 'content': 'Different'}
        ]
      },
      {
        'messages': saved['messages'],
        'messageParents': {'1': 2}
      }
    ]) {
      expect(() => ConversationCodec.mergeNative(saved, patch),
          throwsA(isA<ConversationConflict>()));
    }
  });
  test('same parent and text cannot take another branch’s citation', () {
    final before = saved['messages'] as List;
    final merged = ConversationCodec.mergeNative(saved, {
      'id': 's',
      'updatedAt': 200,
      'messageParents': {'3': 0},
      'messages': [
        before.first,
        before[1],
        {
          'type': 'human',
          'content': {'type': 'text', 'content': 'New?'}
        },
        ...before.skip(1)
      ],
    });
    final view = ConversationCodec.web(merged, 8);
    expect(view['contextSummary'], isNull);
    expect(view['messages'][1]['citations'], isNull);
    expect(view['messages'][3]['id'], 'first');
    expect(view['messages'][3]['citations'], hasLength(1));
    expect(
        () => ConversationCodec.mergeNative(saved, {
              'id': 's',
              'updatedAt': 200,
              'messageParents': {'3': 0},
              'messages': [...before, ...before.skip(1)]
            }),
        throwsA(isA<ConversationConflict>()));
  });
  test('unfinished native reply stays unfinished when viewed on web', () {
    final partial = {
      ...saved,
      'completed': false,
      'messages': saved['messages'].take(2).toList()
    };
    final view = ConversationCodec.web(partial, 7);
    expect(view['readOnly'], isTrue);
    expect(
        () => ConversationCodec.append(partial, {...view, 'pinned': true}, 7),
        throwsA(isA<ConversationConflict>()));
  });
  test('a finished reply may replace its streaming checkpoint', () {
    final original = {
      'updatedAt': 1,
      'completed': false,
      'messages': [
        {'type': 'ai', 'content': 'In'}
      ]
    };
    final finished = {
      'updatedAt': 2,
      'completed': true,
      'messages': [
        {'type': 'ai', 'content': 'In June'}
      ]
    };
    expect(ConversationCodec.mergeNative(original, finished)['messages'],
        finished['messages']);
  });
}
