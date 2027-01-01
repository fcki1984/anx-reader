import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/note_lookup.dart';
import 'package:anx_cloud_server/services/tool_receipts.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'fixtures/shelf_fixture.dart';

void main() {
  test('a broken selector can keep distinct public links, one per search before second ranks', () {
    Map<String, dynamic> hit(String path, {String text = 'excerpt'}) => {
      'url': 'https://example.org/$path',
      'title': 'source $path',
      'snippet': text,
      'private': 'PRIVATE',
    };
    final chosen = rankedWebEvidence([
      [hit('a'), hit('b'), hit('c')],
      [hit('a'), hit('d')],
      [hit('e'), hit('f')],
    ]);
    expect(chosen.map((row) => row['url']), [
      'https://example.org/a', 'https://example.org/e', 'https://example.org/b',
      'https://example.org/d', 'https://example.org/f', 'https://example.org/c',
    ]);
    expect(jsonEncode(chosen), isNot(contains('PRIVATE')));
    expect(rankedWebEvidence([
      [hit('a?token=PRIVATE'), hit('b', text: 'authorization: PRIVATE')],
      [hit('c', text: ''), {'title': 'no URL'}, {'url': 'data:text/html,test', 'snippet': 'bad'}],
    ]), isEmpty);
    final direct = toolReceipt('search_web', 'success', {
      'executor': 'main', 'selectionIssue': 'agent_format', 'results': chosen,
    });
    expect(direct['selectionIssue'], isNull);
  });

  test('long public links and fallback evidence remain intact', () {
    final url = 'https://example.org/${'x' * 8500}';
    final row = {
      'url': url, 'title': '标题' * 140,
      'snippet': '${'摘要' * 560}尾句',
    };
    final evidence = rankedWebEvidence([
      [row, {...row, 'url': '$url?token=PRIVATE'}],
    ]);
    expect(evidence, [row]);
    final receipt = toolReceipt('search_web', 'success', {'results': evidence});
    final source = receipt['details'].single;
    expect(source['url'], url);
    expect(source['title'], row['title']);
    expect(source.containsKey('snippet'), isFalse);
  });

  const passage = {
    'index': 3,
    'bookKey': 'PRIVATE',
    'bookTitle': '渡口',
    'chapter': '第二章',
    'locator': 'PRIVATE',
    'excerpt': '渡船在岸边靠稳。',
    'output': 'PRIVATE',
  };
  final book = toolReceipt('search_book', 'success', {
    'executor': 'agent',
    'retrieval': 'hybrid',
    'indexStatus': 'ready',
    'passages': [passage],
    'query': 'PRIVATE',
    'raw': 'PRIVATE',
  });
  final notes = toolReceipt('search_notes', 'success', {
    'executor': 'main',
    'notes': [
      for (final (i, author) in ['读者想法', 'AI 回复', '读者笔记', '书签'].indexed)
        {
          ...passage,
          'index': i + 4,
          'author': author,
          'excerpt': '$author：讨论 ${i + 1}',
          'noteKey': 'PRIVATE',
          'updated': 'PRIVATE'
        },
    ],
  });
  final web = toolReceipt('search_web', 'success', {
    'executor': 'main',
    'results': [
      {
        'url': 'https://news.example/article?id=12#text',
        'title': '新闻标题',
        'snippet': 'PRIVATE',
        'content': 'PRIVATE',
      },
    ],
  });
  final chapter = toolReceipt('read_chapter', 'success', {
    'title': '第 8 页',
    'page': 8,
    'bookTitle': '文集',
    'content': '${'🌉' * 220}PRIVATE',
    'originalPage': true,
    'locator': 'PRIVATE',
  });

  test(
      'actual note lookup emits a safe receipt and sends each original result only in its tool response',
      () async {
    final directory = await Directory.systemTemp.createTemp('receipt-fixture-');
    final app = AnxCloudApp(dataDir: directory.path);
    addTearDown(() async {
      await app.close();
      await directory.delete(recursive: true);
    });
    await seedShelf(app, count: 1);
    final lookup = NoteLookup(app.db, app.db.getBook(comicKey(1))!, [],
        thoughts: true, replies: true);
    final events = <List<Json>>[];
    final answer = StringBuffer();
    var count = 0;
    final client = MockClient((req) async {
      count++;
      final messages = jsonDecode(req.body)['messages'] as List;
      if (count == 1) {
        expect(messages, hasLength(1));
        return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'tool_calls': [
                      for (final (index, kind)
                          in ['thoughts', 'bookmarks'].indexed)
                        {
                          'id': 'private-tool-$index',
                          'function': {
                            'name': 'search_notes',
                            'arguments': jsonEncode({'kind': kind}),
                          },
                        }
                    ]
                  }
                }
              ]
            }),
            200);
      }
      expect(count, 2);
      final returned = messages.where((m) => m['role'] == 'tool').toList();
      expect(returned, hasLength(2));
      expect(returned.first['content'], contains('水位为什么变了'));
      expect(returned.last['content'], isNot(contains('水位为什么变了')));
      expect(jsonEncode(messages), isNot(contains('toolSteps')));
      for (final item in returned) {
        expect(
            jsonDecode(item['content'] as String), isNot(contains('details')));
      }
      return http.Response('{"choices":[{"message":{"content":"done"}}]}', 200);
    });
    addTearDown(client.close);
    await streamModel(client,
        provider: {'model': 'fixture', 'baseUrl': 'http://localhost'},
        systemPrompt: '',
        messages: [
          {'role': 'user', 'content': 'Question'}
        ],
        tools: {'search_notes': lookup.tool},
        onToolSteps: events.add,
        onDelta: answer.write);
    expect(count, 2);
    expect(answer.toString(), 'done');
    // A second read may already be pending while the first one finishes.
    // The positions, not the completion order, identify the two lookups.
    expect(events, hasLength(4));
    expect(events.first.single['status'], 'pending');
    expect(events[1].map((step) => step['status']), ['pending', 'pending']);
    expect(events[2].map((step) => step['status']),
        unorderedEquals(['success', 'pending']));
    expect(events.last.map((step) => step['status']), ['success', 'success']);
    final receipts = events.last;
    expect(receipts, hasLength(2));
    expect(receipts.first['details'].first['kind'], 'thought');
    expect(receipts.last['details'].single['kind'], 'bookmark');
    final public = jsonEncode(receipts);
    expect(public, contains('山居手记 · 第 1 卷'));
    expect(public, contains('山中来信'));
    expect(public, contains('水位为什么变了'));
    for (final raw in [
      'private-tool-',
      'cbz:',
      'noteKey',
      'readerNoteHlc',
      '从木桥看时间'
    ]) {
      expect(public, isNot(contains(raw)));
    }
  });

  test('ordered tool previews are typed, bounded and stable after rereading',
      () {
    expect(book['details'], [
      {
        'kind': 'passage',
        'index': 3,
        'bookTitle': '渡口',
        'chapter': '第二章',
        'excerpt': '渡船在岸边靠稳。',
      },
    ]);
    expect(book['returned'], 1);
    expect(book['executor'], 'agent');
    expect(book['retrieval'], 'hybrid');
    expect(book['indexStatus'], 'ready');
    expect((notes['details'] as List).map((e) => e['kind']),
        ['thought', 'reply', 'note', 'bookmark']);
    expect(web['details'], [
      {
        'kind': 'web',
        'title': '新闻标题',
        'url': 'https://news.example/article?id=12#text',
      },
    ]);
    expect(chapter['details'].single['excerpt'], '${'🌉' * 200}…');
    expect(chapter['details'].single['chapter'], '第 8 页');
    expect(chapter['originalPage'], isTrue);
    final steps = [book, notes, web, chapter];
    final copy = messageToolReceipts(
        {'type': 'ai'}, jsonDecode(jsonEncode(steps)),
        allowLegacy: false);
    expect(copy, steps);
    expect(jsonEncode(steps), isNot(contains('PRIVATE')));
    expect(messageToolReceipts({'type': 'human'}, steps, allowLegacy: false),
        isEmpty);
  });

  test('missing, stale, failed and successful empty calls stay distinct', () {
    for (final state in [
      'stale',
      'missing',
      'unavailable',
      'empty',
      'failed'
    ]) {
      final result = toolReceipt('search_book', 'success', {
        'bookTitle': '文集',
        'retrieval': 'none',
        'indexStatus': state,
        'passages': [passage],
        'message': 'PRIVATE',
      });
      expect(result['indexStatus'], state);
      expect(result['bookTitle'], '文集');
      expect(result['details'], isNull);
      expect(result['retrieval'], 'none');
      expect(result['executor'], isNull);
      expect(jsonEncode(result), isNot(contains('PRIVATE')));
    }
    final limited = toolReceipt('search_book', 'success', {
      'indexStatus': 'limited',
      'retrieval': 'keyword',
      'passages': [passage],
      'message': 'PRIVATE',
    });
    expect(limited['indexStatus'], 'limited');
    expect(limited['details'], book['details']);
    expect(jsonEncode(limited), isNot(contains('PRIVATE')));
    for (final method in ['semantic', 'keyword', 'hybrid']) {
      final empty = toolReceipt('search_book', 'success', {
        'executor': 'main',
        'retrieval': method,
        'passages': [],
        'indexStatus': 'ready',
      });
      expect(empty['returned'], 0);
      expect(empty['retrieval'], method);
      expect(empty['details'], isNull);
      expect(empty['executor'], 'main');
    }
    for (final status in ['pending', 'failed']) {
      expect(toolReceipt('search_book', status, {'error': 'PRIVATE', ...book}),
          {'name': 'search_book', 'status': status});
    }
  });

  test(
      'keeps all eligible results, excludes unknown authors, raw input, credentials and markup',
      () {
    final receipt = toolReceipt('search_notes', 'success', {
      'notes': [
        for (final item in [
          {'author': 'PRIVATE', 'excerpt': 'PRIVATE'},
          {'author': 'AI 回复', 'excerpt': 'Bearer PRIVATE'},
          {'author': '读者笔记', 'excerpt': '<think>PRIVATE</think>'},
          {'author': '读者想法', 'excerpt': 'sk-PRIVATE'},
          {'author': '书签', 'excerpt': 'password=PRIVATE'},
        ])
          item,
        for (var n = 0; n < 80; n++)
          {'author': '读者笔记', 'excerpt': '观察\n$n', 'index': n + 1},
      ],
      'executor': 'PRIVATE',
      'params': 'PRIVATE',
      'error': 'PRIVATE',
    });
    expect(receipt['returned'], 85);
    expect(receipt['details'], hasLength(80));
    expect(receipt['details'].last['excerpt'], '观察 79');
    expect(messageToolReceipts({'type': 'ai'}, [receipt], allowLegacy: false),
        [receipt]);
    expect(jsonEncode(receipt), isNot(contains('PRIVATE')));
    final action = toolReceipt('create_book_note', 'success', {
      'requiresConfirmation': true,
      'count': 1,
      'details': notes['details'],
      'notes': [passage],
      'content': 'PRIVATE',
      'proposal': 'PRIVATE',
    });
    expect(action['requiresConfirmation'], isTrue);
    expect(action['details'], isNull);
    expect(jsonEncode(action), isNot(contains('PRIVATE')));
  });

  test('web previews require a safe absolute link and never include snippets',
      () {
    final bad = [
      'javascript:alert(1)',
      '//host.example/article',
      'data:text/plain,PRIVATE',
      'https://user:PRIVATE@news.example/',
      'https://news.example/?api_key=PRIVATE',
      'https://news.example/?access%5ftoken=PRIVATE',
      'https://news.example/?X-Amz-Signature=PRIVATE',
      'https://news.example/\\PRIVATE',
      'https://news.example/?q=space here',
      'https://news.example:0/',
      'https://news.example:65536/',
      'https://news.example/%GG',
      'https://news.example/%FF',
    ];
    for (final url in bad) {
      final receipt = toolReceipt('search_web', 'success', {
        'results': [
          {'title': 'PRIVATE', 'url': url}
        ],
      });
      expect(receipt['details'], isNull, reason: url);
    }
    final result = toolReceipt('search_web', 'success', {
      'results': [
        {
          'url': 'http://news.example/post',
          'title': '<script>PRIVATE</script>'
        },
      ]
    });
    expect(result['details'].single['title'], 'news.example');
  });

  test(
      'revalidates stored fields and ignores fake inline or native search details',
      () {
    final rows = messageToolReceipts({
      'type': 'ai'
    }, [
      {
        ...web,
        'details': [
          {'url': 'javascript:PRIVATE', 'title': 'PRIVATE'},
          {...web['details'].first as Map, 'input': 'PRIVATE'},
        ],
      },
      {
        ...notes,
        'details': [
          {'kind': 1, 'excerpt': 'PRIVATE'},
          {'kind': 'web', 'url': 'http://example.org/', 'excerpt': 'PRIVATE'},
          {'kind': 'note', 'excerpt': '读者笔记：看见了。', 'raw': 'PRIVATE'},
        ],
      },
      {
        ...book,
        'indexStatus': 'PRIVATE',
        'executor': 'PRIVATE',
        'retrieval': 'PRIVATE',
        'details': [
          {'excerpt': 'apiKey: PRIVATE'}
        ],
      },
    ], allowLegacy: false);
    expect(rows.first, web);
    expect(rows[1]['details'], hasLength(1));
    expect(rows[2]['details'], isNull);
    expect(jsonEncode(rows), isNot(contains('PRIVATE')));
    final payload = Uri.encodeComponent(base64Encode(utf8.encode(jsonEncode({
      'name': 'search_book',
      'status': 'ok',
      'data': {
        'passages': [passage],
        'details': book['details']
      },
    }))));
    final native = messageToolReceipts({
      'type': 'ai',
      'reasoningContent':
          "<tool-step name='search_book' status='success' output_b64='$payload'/>",
    }, null, allowLegacy: true);
    expect(native.single,
        {'name': 'search_book', 'status': 'success', 'returned': 1});
  });

  for (final interruption in [null, 'stopped', 'interrupted']) {
    test(
        'reopening a reply (${interruption ?? 'complete'}) preserves one set of steps outside prompts',
        () {
      final steps = [
        book,
        notes,
        web,
        if (interruption != null) toolReceipt('search_notes', 'pending'),
      ];
      final row = ConversationCodec.append(
          null,
          {
            'id': 'chat',
            'updatedAtMs': 100,
            'messages': [
              {'id': 'q', 'role': 'user', 'content': '问题'},
              {
                'id': 'a',
                'role': 'assistant',
                'content': '公开答复',
                if (interruption != null) 'interruption': interruption,
              },
            ],
            '_toolSteps': steps,
          },
          0);
      final copy = ConversationCodec.web(jsonDecode(jsonEncode(row)), 1);
      expect(copy['messages'], hasLength(2));
      final answer = copy['messages'].last;
      expect(answer['interruption'], interruption);
      expect(answer['toolSteps'], steps);
      expect(answer['content'], '公开答复');
      expect(jsonEncode(ConversationCodec.prompt(copy)), isNot(contains('渡船')));
      expect(ConversationCodec.searchableText(row), ['问题', '公开答复']);
      expect(jsonEncode(row['messages']), isNot(contains('渡船')));
      expect(jsonEncode(row), isNot(contains('PRIVATE')));
    });
  }
}
