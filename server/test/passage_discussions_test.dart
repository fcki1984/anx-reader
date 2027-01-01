import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/routes/passage_discussions.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/chat_selection.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/other_book_tools.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../test/fixtures/embedding_bench/sample_book.dart';

void main() {
  test('only visible Markdown markers and available view sources are used', () {
    expect(
        usedPassageNumbers({
          'content': r'''[1] [来源：2、3（卷一，2）] [Source:5,2] [2]
![6] \[7] [8](url) [9]: url `[10]`
```dart
[11]
```
```cards
- 问 => 答 [12]
```
~~~example
[13]
~~~''',
          'visualization': {
            'available': true,
            'sources': [14],
            'additionalViews': [
              {
                'available': true,
                'sources': [15]
              },
              {
                'available': false,
                'sources': [16]
              },
            ]
          }
        }),
        {1, 2, 3, 5, 12, 14, 15});
  });

  test('long labels and safe sparse numbers resolve only exact saved indices',
      () async {
    final text =
        '[来源：1000001（${'卷一' * 300}），9007199254740991、9007199254740993、${'9' * 100000}、7]';
    final answer = <String, dynamic>{
      'role': 'assistant',
      'id': 'a',
      'content': text,
      'citations': [
        {'index': 9007199254740992, 'locator': 'rounded'},
        {'index': 1000001, 'locator': 'actual'},
        {'index': 1, 'locator': 'first'},
        {'index': 9007199254740991, 'locator': 'last-safe'},
      ],
      'visualization': {
        'available': true,
        'sources': [0, -1, 9007199254740992]
      },
    };
    expect(usedPassageNumbers(answer), {1000001, 9007199254740991, 7});
    final rows = await discussionQuestions({
      'id': 's',
      'messages': <Document>[
        {'id': 'q', 'role': 'user', 'content': '问题'},
        answer
      ],
    }, (source) async => source['locator']);
    expect(rows.single['answers'].single['locators'], ['actual', 'last-safe']);
  });

  test(
      'hidden tool steps preserve answer versions and duplicate citation ids are ambiguous',
      () async {
    final questions = await discussionQuestions({
      'id': 's',
      'messages': <Document>[
        {'id': 'q', 'role': 'user', 'content': '问题'},
        {'id': 'tool', 'role': 'assistant', 'internal': true, 'content': '[1]'},
        {
          'id': 'a',
          'role': 'assistant',
          'content': '[1]',
          'citations': [
            {'index': 1, 'locator': 'bad1'},
            {'index': 1, 'locator': 'bad2'}
          ]
        },
        {
          'id': 'a2',
          'parent': 0,
          'role': 'assistant',
          'content': '[1,2]',
          'citations': [
            {'index': 1, 'locator': 'here'},
            {'index': 2, 'locator': 'here'}
          ]
        },
      ]
    }, (source) async => source['locator']);
    expect(questions.single['turn'], 1);
    expect(questions.single['answers'], [
      {
        'answerId': 'a2',
        'version': 2,
        'locators': ['here']
      }
    ]);
  });

  late Directory dir;
  late AnxCloudApp app;
  late String sha;
  const key = 'book';
  const position = 'epubcfi(/6/2[part]!/4/2,/1:3,/1:20)';
  const wrong = 'epubcfi(/6/4[next]!/4/2,/1:3,/1:20)';
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('discussion-origin-');
    app = AnxCloudApp(dataDir: dir.path);
    final path = '${dir.path}/synthetic.epub';
    writeEpub(path, '<p>渡口上有棵白桦，在这本书里只有一次。</p><p>同名句子在这里</p><p>同名句子在这里</p>');
    final blob = await app.blobStore.putBytes(await File(path).readAsBytes(),
        kind: 'book', originalFileName: 'synthetic.epub');
    app.db.registerBlob(blob);
    sha = blob.sha256;
    app.db.db.execute('''
      INSERT INTO books(book_key,title,file_md5,file_sha256,format,
        create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq)
      VALUES (?, '同名书', ?, ?, 'epub', '', '', '', '', '', 1)
    ''', [key, blob.md5, sha]);
  });
  tearDown(() async {
    await app.close();
    await dir.delete(recursive: true);
  });

  Document source([String locator = position]) => {
        'bookKey': key,
        'fileSha256': sha,
        'bookTitle': '同名书',
        'chapter': '第一章',
        'locator': locator,
        'excerpt': '渡口上有棵白桦',
      };
  void save(String id, List<Document> refs,
      {String? book,
      String reply = '回答 [1]',
      bool archived = false,
      bool deleted = false,
      List<Document>? selections}) {
    final prompt = selections == null
        ? '问题'
        : '「${ChatSelection.joined(selections)}」\n比较这些段落';
    final data = ConversationCodec.native({
      'id': id,
      'updatedAtMs': 1,
      if (book != null) 'bookKey': book,
      'archived': archived,
      'messages': [
        {'id': 'q', 'role': 'user', 'content': prompt},
        {
          'id': 'a',
          'role': 'assistant',
          'content': reply,
          'citations': [
            for (final (i, ref) in refs.indexed) {...ref, 'index': i + 1},
          ]
        },
      ]
    });
    if (selections != null) {
      data['_webMeta'].first['_selection'] =
          ChatSelection.storeMany(selections, prompt);
    }
    app.db.db.execute('''
      INSERT INTO ai_sessions(session_id,payload_json,hlc,is_deleted,server_seq) VALUES (?,?,'',?,?)
    ''', [id, jsonEncode(data), deleted ? 1 : 0, app.db.historyRevision + 1]);
  }

  Future<List> load({String? edition, int status = 200, int? page}) async {
    final uri = Uri.http('localhost', '/api/ai/passage-discussions', {
      'bookKey': key,
      'fileSha256': edition ?? sha,
      if (page != null) 'page': '$page',
    });
    final response =
        await passageDiscussions(Request('GET', uri), app.db, app.fts);
    final payload = jsonDecode(await response.readAsString());
    expect(response.statusCode, status, reason: payload.toString());
    return payload['questions'] ?? [];
  }

  test(
      'uses the edition of each saved source across books, free chat, archives and deleted history',
      () async {
    save('free', [source(wrong), source()], reply: '只用第二处 [2]，没有引用第一处。');
    save('cross', [source()], book: 'other', archived: true);
    save('candidate', [source()], book: key, reply: '随便说说');
    save('deleted', [source()], deleted: true);
    save('old', [
      {...source(), 'fileSha256': 'previous'},
      source(wrong)
    ]);
    save('same-title', [
      {...source(), 'bookKey': 'different'}
    ]);
    save('missing-edition', [source()..remove('fileSha256')]);
    save('wrong-version', [source()], book: key, reply: '[42] [1](url)');
    final rows = await load();
    expect(rows.map((q) => q['sessionId']), ['cross', 'free']);
    expect(rows.first['archived'], true);
    for (final q in rows) {
      expect(q['messageId'], 'q');
      expect(q['answers'].single['answerId'], 'a');
      expect(q['answers'].single['locators'], [position]);
    }
    expect(jsonEncode(rows), isNot(contains('随便说说')));
    expect(jsonEncode(rows), isNot(contains('第一处')));
    expect(jsonEncode(rows), isNot(contains(wrong)));
    await load(edition: 'new-edition', status: 409);
  });

  test(
      'a saved multi-book question is one discussion even without answer markers',
      () async {
    final selected = {
      ...source()..remove('excerpt'),
      'entityKey': 'entity',
      'anchor': 'anchor',
      'format': 'epub',
      'sectionIndex': 0,
      'sectionTotal': 2,
      'text': '渡口上有棵白桦',
    };
    save('free', [], selections: [
      selected,
      {...selected, 'bookKey': 'another', 'locator': wrong},
      {...selected, 'entityKey': 'another-source'}
    ]);
    final row = (await load()).single;
    expect(row['snippet'], '比较这些段落');
    expect(row['locators'], [position]);
    expect(row['answers'].single['answerId'], 'a');
  });

  test('a single symbol is linked by its range, never by its text alone',
      () async {
    await app.fts.indexBookIfNeeded(key);
    const cfi = 'epubcfi(/6/2[part]!/4/2,/1:0,/1:1)';
    save('located', [
      {...source(cfi), 'excerpt': '渡'}
    ]);
    save('unlocated', [
      {...source(''), 'excerpt': '渡'}
    ]);
    final row = (await load()).single;
    expect(row['sessionId'], 'located');
    expect(row['answers'].single['locators'], [cfi]);
  });

  test(
      'only complete unique context or verified indexed blocks restore a missing range',
      () async {
    save('unique', [source('')]);
    save('ambiguous', [
      {...source(''), 'excerpt': '同名句子在这里'}
    ]);
    save('clipped', [
      {...source(''), 'excerpt': '渡口上有棵白桦…'}
    ]);
    save('different-section', [
      {...source(''), 'sectionIndex': 1}
    ]);
    expect(await load(), isEmpty);
    await app.fts.indexBookIfNeeded(key);
    final hit =
        (await app.fts.passagePage('白桦', book: key, exact: true)).hits.single;
    save('hit', [passageCitation(hit)], book: 'another');
    final rows = await load();
    expect(rows.map((q) => q['sessionId']), ['hit', 'unique']);
    final locators = rows
        .map((q) => q['answers'].single['locators'].single as String)
        .toList();
    expect(
        locators.every((cfi) =>
            cfi.startsWith('epubcfi(') &&
            cfi.contains('!') &&
            cfi.contains(',')),
        isTrue);
    expect(locators.first, isNot(locators.last));
  });

  test(
      'corrected PDF text needs fresh local alignment, but the original image box remains stable',
      () async {
    app.db.db.execute("UPDATE books SET format='pdf' WHERE book_key=?", [key]);
    const box = 'pdf-rect:v1:p=2&r=0.1,0.2,0.6,0.8';
    save('box', [
      {...source(box), 'pdfRevision': 'past'}
    ]);
    save('stale-offset', [
      {...source('pdf-sel:v1:p=2&s=4&e=9'), 'pdfRevision': 'past'}
    ]);
    save('conflict', [
      {...source('epubcfi(/6/4)'), 'sectionIndex': 9}
    ]);
    expect((await load()).single['sessionId'], 'box');
    final rows = await load(page: 2);
    expect(rows.map((q) => q['sessionId']), ['stale-offset', 'box']);
    expect(rows.first['answers'].single['locators'], [
      {'page': 2, 'text': '渡口上有棵白桦'}
    ]);
    expect(rows.last['answers'].single['locators'], [box]);
  });

  test(
      'only the requested PDF page can provide text for a local native-page check',
      () async {
    app.db.db.execute("UPDATE books SET format='pdf' WHERE book_key=?", [key]);
    save('full', [source('epubcfi(/6/4)')]);
    save('clipped', [
      {...source('epubcfi(/6/4)'), 'excerpt': '…白桦'}
    ]);
    save('other', [source('epubcfi(/6/8)')]);
    expect(await load(), isEmpty);
    final rows = await load(page: 2);
    expect(rows.single['sessionId'], 'full');
    expect(rows.single['answers'].single['locators'], [
      {'page': 2, 'text': '渡口上有棵白桦'}
    ]);
  });
}
