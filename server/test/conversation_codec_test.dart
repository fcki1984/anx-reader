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
      'native and web model choices travel without credentials and stay tied to a turn',
      () {
    final tag = '${'a' * 64}:responses';
    final pin = {
      'id': 'site',
      'model': 'alias',
      'mode': 'explicit',
      'endpoint': tag
    };
    final row = ConversationCodec.append(
        null,
        {
          'id': 's',
          'updatedAtMs': 100,
          '_service': 'site',
          '_model': 'alias',
          '_modelSelection': 'explicit',
          '_modelEndpoint': tag,
          'messages': [
            {'role': 'user', 'content': 'One', 'id': 'q'},
            {
              'role': 'assistant',
              'content': 'Answer',
              'model': 'alias',
              'id': 'a'
            },
          ],
        },
        0);
    final native = ConversationCodec.forClient(row)..remove('_webMeta');
    expect(native['modelChoice'], pin);
    final echo = ConversationCodec.mergeNative(row, native);
    expect(echo, row);
    final updated = ConversationCodec.mergeNative(row, {
      ...native,
      'updatedAt': 300,
      'messages': [
        ...native['messages'],
        {
          'type': 'human',
          'content': {'type': 'text', 'content': 'Two'}
        },
        {'type': 'ai', 'content': 'Second answer'},
      ],
      'modelChoice': {'id': 'site', 'model': 'alias', 'mode': 'scene'},
    });
    final view = ConversationCodec.web(updated, 4);
    expect(view['modelSelection'], 'scene');
    expect(view.containsKey('modelEndpoint'), isFalse);
    expect(
        ConversationCodec.web(
            {...native, 'modelChoice': pin}, 5)['modelEndpoint'],
        tag);
    for (final invalid in [
      {...pin, 'id': 'wrong'},
      {...pin, 'model': 'wrong'},
      {...pin, 'endpoint': 'https://private.invalid'},
    ]) {
      final doc = {...native, 'modelChoice': invalid};
      expect(ConversationCodec.web(doc, 5), isNot(contains('modelEndpoint')));
      expect(ConversationCodec.forClient(doc), isNot(contains('modelChoice')));
    }
    final again = ConversationCodec.append(
        updated,
        {
          ...view,
          'updatedAtMs': 400,
          '_service': 'site',
          '_model': 'alias',
          '_modelSelection': 'explicit',
          '_modelEndpoint': tag,
          'messages': [
            ...view['messages'],
            {'role': 'user', 'content': 'Three', 'id': 'q3'},
            {
              'role': 'assistant',
              'content': 'Third answer',
              'model': 'alias',
              'id': 'a3'
            },
          ],
        },
        4);
    expect(again, isNot(contains('modelChoice')));
    expect(ConversationCodec.forClient(again)['modelChoice'], pin);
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

  test(
      'a clone keeps immutable context but never receives a proposal or a grant',
      () {
    final source = ConversationCodec.append(
        null,
        {
          'id': 'original',
          'updatedAtMs': 100,
          'messages': [
            {'role': 'user', 'id': 'q', 'content': 'Original question'},
            {'role': 'assistant', 'id': 'a', 'content': 'Answer'}
          ],
          '_proposals': [
            {
              'id': 'one',
              'sessionId': 'original',
              'state': 'pending',
              'plan': 'private'
            }
          ],
          '_toolSteps': [
            {'name': 'calculator', 'status': 'success'},
            {'name': 'manage_chats', 'status': 'pending'}
          ],
        },
        0)
      ..['grants'] = ['manage_chats']
      ..['sendImage'] = true
      ..['evidence'] = {
        '1': {
          'citations': [
            {'number': 1, 'chapter': 'Chapter one'}
          ]
        }
      };
    final copy = ConversationCodec.clone(source, 1, 'copy', 1, 200);
    final view = ConversationCodec.web(copy, 2);
    expect(copy, isNot(contains('grants')));
    expect(copy, isNot(contains('sendImage')));
    expect(copy['_webMeta'].last, isNot(contains('proposals')));
    expect(copy['_webMeta'].last['toolSteps'].single['name'], 'calculator');
    expect(view['messages'].last['citations'].single['nativeRef'],
        {'sessionId': 'copy', 'revision': 2, 'position': 1, 'number': 1});
    expect(source['_webMeta'].last['proposals'].single['state'], 'pending');
    expect(ConversationCodec.messageVersions(copy),
        isNot(ConversationCodec.messageVersions(source)));
  });

  test(
      'identical regenerated answers retain separate identities through native reorder',
      () {
    final original = ConversationCodec.append(
        null,
        {
          'id': 's',
          'updatedAtMs': 100,
          'messages': [
            {'role': 'user', 'id': 'q', 'content': 'Question'},
            {
              'role': 'assistant',
              'id': 'a',
              'content': 'Same answer',
              'citations': [
                {'index': 1}
              ]
            }
          ],
        },
        0);
    final web = ConversationCodec.web(original, 1);
    final both = ConversationCodec.append(
        original,
        {
          ...web,
          '_retry': 'a',
          'messages': [
            ...web['messages'],
            {'role': 'assistant', 'id': 'a2', 'content': 'Same answer'}
          ]
        },
        1);
    final versions = ConversationCodec.messageVersions(both);
    expect(versions[1], isNot(versions[2]));
    final merged = ConversationCodec.mergeNative(both, {
      ...both,
      'activeTip': 1,
      'branchIds': {'1': both['branchIds']['2']},
    });
    final reordered = ConversationCodec.web(merged, 3);
    expect(reordered['messages'][2]['id'], 'a');
    expect(reordered['messages'][2]['citations'], hasLength(1));
    expect(reordered['messages'][1]['id'], 'a2');
    expect(reordered['messages'][1]['citations'], isNull);
    expect(ConversationCodec.branch(reordered).last['id'], 'a2');
  });

  test(
      'native proposal previews stay out of copies, read receipts remain visible',
      () {
    final original = {
      'id': 'source',
      'createdAt': 10,
      'updatedAt': 20,
      'completed': true,
      'messages': [
        {
          'type': 'human',
          'content': {'type': 'text', 'content': 'Question'}
        },
        {
          'type': 'ai',
          'content':
              "<tool-step name='apply_book_tags' status='success' output='pending-plan'/><reply text='Answer'/>",
          'reasoningContent':
              "<tool-step name='create_book_note' status='success' output='draft-note'/><tool-step name='search_book' status='success'/><tool-step name='calculator' status='pending'/>"
        },
      ],
    };
    final copy = ConversationCodec.clone(original, 1, 'copy', 1, 200);
    final reply = ConversationCodec.web(copy, 2)['messages'].last;
    expect(reply['content'], 'Answer');
    expect(reply['toolSteps'].single['name'], 'search_book');
    expect(copy['messages'].last['content'], isNot(contains('pending-plan')));
    expect(copy['messages'].last['reasoningContent'],
        isNot(contains('draft-note')));
    expect((original['messages'] as List).last['content'],
        contains('pending-plan'));
  });

  test(
      'a legacy native metadata edit cannot strip existing branch ids or selected path',
      () {
    final source = {
      'id': 'legacy',
      'createdAt': 10,
      'updatedAt': 20,
      'completed': true,
      'messageParents': {'2': 0},
      'activeTip': 1,
      'branchIds': {'2': 'alternative'},
      'messages': [
        {
          'type': 'human',
          'content': {'type': 'text', 'content': 'Question'}
        },
        {'type': 'ai', 'content': 'Original'},
        {'type': 'ai', 'content': 'Another'},
      ]
    };
    final incoming = {...source, 'customTitle': 'Updated'}
      ..remove('activeTip')
      ..remove('branchIds');
    final merged = ConversationCodec.mergeNative(source, incoming);
    expect(merged['activeTip'], 1);
    expect(merged['customTitle'], 'Updated');
    expect(ConversationCodec.messageVersions(merged),
        ConversationCodec.messageVersions(source));
  });
}
