import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/chat_selection.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  const cfi = 'epubcfi(/6/2[part]!/4/2/4/1:1)';
  const chapter = '选中时的第一章';
  final selected = '甲' * 259 + '🌙「嵌套引文」\n' + '渡口' * 5000 + '原文末字';
  const sid = 'selected-book-thread';
  final question = {
    'role': 'user',
    'id': 'first-question',
    'content': '> 【已固定的引用】\n> 另一段材料\n\n「$selected」\n这里指什么？',
  };

  test('legacy long excerpts require a unique full quote on this answer', () {
    final text = '甲' * 261 + '原文最后一句';
    final ref = {
      'index': 1,
      'bookKey': 'book',
      'locator': cfi,
      'chapter': chapter,
      'excerpt': '${text.substring(0, 260)}…',
    };
    String? recover(String content, [Document? patch]) {
      final raw = ConversationCodec.native({
        'id': sid,
        'bookKey': 'book',
        'updatedAtMs': 1,
        'messages': [
          {...question, 'content': content},
          {
            'id': 'reply',
            'role': 'assistant',
            'content': '答复',
            'citations': [
              {...ref, ...?patch}
            ]
          },
        ],
      });
      final reply = ConversationCodec.web(raw, 1)['messages'].last;
      expect(reply['selection'], isNull);
      return reply['legacySelectionText'];
    }

    final original = '> 【固定引用】\n> 另一段选文\n\n「$text」\n问题';
    expect(recover(original), text);
    expect(recover(original, {'bookKey': 'elsewhere'}), isNull);
    expect(recover(original, {'locator': ''}), isNull);
    expect(recover(original, {'index': 2}), isNull);
    expect(recover('「$text」\n「不能推断是选文还是问题」\n继续'), isNull);
    expect(recover('正文中提到 $text'), isNull);
    expect(recover('「被修改的$text」\n提问'), isNull);
  });

  test(
      'web previews do not cut supplementary characters or determine eligibility',
      () {
    expect(ChatSelection.preview(selected), '甲' * 259 + '…');
    expect(ChatSelection.preview('书' * 260), '书' * 260);
    expect(ChatSelection.preview('书' * 261), '书' * 260 + '…');
    final source = {
      'bookKey': 'book',
      'fileSha256': 'edition',
      'locator': cfi,
      'chapter': chapter,
      'text': selected,
    };
    final content = question['content']!;
    final saved = ChatSelection.store(source, content);
    expect(saved, isNot(contains('text')));
    expect(ChatSelection.read(saved, content, 'book'), source);
    expect(ChatSelection.read(saved, content.replaceFirst('末字', '改字'), 'book'),
        isNull);
    expect(ChatSelection.read(saved, content, 'another-book'), isNull);
    expect(
        ChatSelection.read(
            ChatSelection.store(source, '正文在另外的字段'), '正文在另外的字段', 'book'),
        source);
  });

  group('local model, versioned selection and mark', () {
    late AnxCloudApp app;
    late Handler handle;
    late Map<String, String> headers;
    late String book, sha, notes;
    late List<Document> calls;
    late bool failNext;

    Future<String> call(String method, String path,
        {Object? body,
        int status = 200,
        Map<String, String> extra = const {}}) async {
      final req = Request(method, Uri.parse('http://localhost/api/$path'),
          headers: {...headers, ...extra},
          body: body == null ? null : jsonEncode(body));
      final response = await handle(req);
      final raw = await response.readAsString();
      expect(response.statusCode, status,
          reason:
              '$method $path ${raw.substring(0, raw.length.clamp(0, 250))}');
      return raw;
    }

    Future<Document> session() async =>
        jsonDecode(await call('GET', 'ai/sessions'))['sessions']
            .singleWhere((s) => s['id'] == sid);

    Document selection() => {
          'bookKey': book,
          'fileSha256': sha,
          'locator': cfi,
          'chapter': chapter,
          'text': selected,
        };

    Document initial() => {
          'submissionId': 'original-selected-question',
          'sessionId': sid,
          'bookKey': book,
          'fileSha256': sha,
          'messages': [question],
          'sessionWrite': {
            'id': sid,
            'bookKey': book,
            'messages': [question]
          },
          'chapterTitle': '打开编辑器后翻到的另一章',
          'selectedChapter': chapter,
          'selectedText': selected,
          'selectedCfi': cfi,
        };

    Document retry(Document current, String id) => {
          'submissionId': id, 'sessionId': sid,
          'bookKey': book, 'fileSha256': app.db.getBook(book)!.fileSha256,
          'revision': current['revision'],
          'retryMessageId': current['messages'].last['id'],
          'messages': [question],
          // A stale tab must not substitute a newer passage on a historical retry.
          'selectedText': '新草稿里的选文', 'selectedCfi': 'another-page',
          'selectedChapter': '新草稿里的章节',
        };

    Future<Document> mark({String type = 'highlight'}) async =>
        jsonDecode(await call('POST', notes, status: 201, body: {
          'fileSha256': sha,
          'type': type,
          'cfi': cfi,
          'chapter': chapter,
          'content': selected,
          'readerNote': '原来的手记  ',
        }));

    Future<String> append(Document note,
            {int status = 200, Document? patch, Map<String, String>? extra}) =>
        call('PUT', 'notes/${Uri.encodeComponent(note['noteKey'])}',
            status: status,
            extra: {
              'x-anx-base-seq': '${note['serverSeq']}',
              ...?extra,
            },
            body: {
              'bookKey': book,
              'fileSha256': sha,
              'appendSelection': {'locator': cfi, 'text': selected},
              'readerNote': '原来的手记  \n\n---\n完整答复',
              ...?patch,
            });

    Future<void> useBrowser(String name) async {
      final user =
          await app.auth.createWebSession(deviceName: name, userAgent: 'test');
      headers = {
        'cookie': app.auth
            .buildSetCookieHeader(user.sessionToken, isHttps: false)
            .split(';')
            .first,
        'x-anx-device': user.deviceId,
        'x-anx-client': 'web',
        'x-anx-library': app.db.libraryId,
        'x-anx-generation': app.db.generation,
        'content-type': 'application/json',
      };
    }

    setUp(() async {
      final dir =
          await Directory.systemTemp.createTemp('reader-chat-selection-');
      app = AnxCloudApp(dataDir: dir.path);
      handle = app.buildHandler();
      final model = await HttpServer.bind('127.0.0.1', 0);
      calls = [];
      failNext = false;
      addTearDown(() async {
        await model.close(force: true);
        await app.close();
        await dir.delete(recursive: true);
      });
      model.listen((req) async {
        calls.add(jsonDecode(await utf8.decoder.bind(req).join()));
        final res = req.response;
        if (failNext) {
          res.statusCode = 503;
          failNext = false;
        } else {
          res.headers.contentType =
              ContentType('text', 'event-stream', charset: 'utf-8');
          res.write(
              'data: {"choices":[{"index":0,"delta":{"content":"完整答复"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n');
        }
        await res.close();
      });
      await useBrowser('first');
      await call('PUT', 'services/config', body: {
        'ai': {
          'activeProviderId': 'local',
          'providers': [
            {
              'id': 'local',
              'protocol': 'openai',
              'baseUrl': 'http://127.0.0.1:${model.port}/v1',
              'model': 'fixture'
            }
          ]
        }
      });
      final upload = await handle(Request(
          'POST', Uri.parse('http://localhost/api/books/import'),
          headers: {...headers, 'x-filename': 'sample.txt'},
          body: utf8.encode('第一章 合成文本\n$selected')));
      expect(upload.statusCode, 201);
      book = jsonDecode(await upload.readAsString())['bookKey'];
      sha = app.db.getBook(book)!.fileSha256!;
      notes = 'books/${Uri.encodeComponent(book)}/notes';
    });

    test(
        'complete original, chapter and edition survive save, retry, clone and another tab',
        () async {
      final original = await mark();
      final response = await call('POST', 'ai/chat/stream', body: initial());
      expect(response, contains('event: done'));
      expect(calls, hasLength(1));
      final input = (calls.single['messages'] as List)
          .map((m) => m['content'])
          .join('\n');
      expect(input.split(selected), hasLength(2));
      expect(input, contains(chapter));
      expect(input, isNot(contains('打开编辑器后翻到的另一章')));
      await useBrowser('another-device');
      final first = await session();
      final entries = first['messages'] as List;
      expect(entries.length, 2);
      expect(entries.first['selection'], selection());
      expect(entries.first['quotedSelection'], true);
      expect(entries.last['selection'], selection());
      expect(entries.last['quotedSelection'], true);
      expect(entries.last['citations'].single['excerpt'],
          ChatSelection.preview(selected));
      expect(entries.last['citations'].single['chapter'], chapter);
      final raw = app.db.db.select(
          'SELECT payload_json FROM ai_sessions WHERE session_id=?',
          [sid]).single;
      final stored = jsonDecode(raw['payload_json']) as Document;
      final packed = stored['_webMeta'].first['_selection'];
      expect(packed, isNot(contains('text')));
      expect(packed['length'], selected.length);
      expect(jsonEncode(entries), isNot(contains('"_selection"')));

      final echoed = ConversationCodec.forClient(stored)..remove('_webMeta');
      final merged = ConversationCodec.mergeNative(stored, echoed);
      expect(ConversationCodec.web(merged, 2)['messages'].last['selection'],
          selection());
      packed['digest'] = 'mismatched';
      final damaged = ConversationCodec.web(stored, 2)['messages'].last;
      expect(damaged['selection'], isNull);
      expect(damaged['quotedSelection'], isNull);
      expect(damaged['legacySelectionText'], isNull);

      // Browser-supplied response fields cannot rewrite the original source.
      await call('PUT', 'ai/sessions/$sid', body: {
        ...first,
        'customTitle': '改个标题',
        '_selection': {...selection(), 'text': '伪造的文本'},
        'messages': [
          for (final m in entries)
            {
              ...m as Map,
              'selection': {...selection(), 'text': '伪造的文本'}
            }
        ],
      });
      final renamed = await session();
      expect(renamed['messages'].last['selection'], selection());
      final again = await call('POST', 'ai/chat/stream',
          body: retry(renamed, 'retry-original-selection'));
      expect(again, contains('event: done'));
      expect(jsonEncode(calls.last), isNot(contains('新草稿')));
      final updated = await session();
      expect(updated['messages'].last['selection'], selection());
      expect(updated['messages'].last['parent'], 0);
      final copy = jsonDecode(await call('POST', 'ai/sessions/$sid/clone',
          body: {'revision': updated['revision'], 'tip': 1}))['session'];
      expect(copy['messages'].first['selection'], selection());
      expect(copy['messages'].last['selection'], selection());

      const operation = {'x-anx-operation': 'original-note-append-once'};
      final saved = jsonDecode(await append(original, extra: operation));
      expect(saved['content'], selected);
      expect(saved['readerNote'], '原来的手记  \n\n---\n完整答复');
      expect(saved['chapter'], chapter);
      expect(jsonDecode(await append(original, extra: operation))['serverSeq'],
          saved['serverSeq']);
      await append(original, status: 409);
      final current = jsonDecode(await call('GET', notes))['notes'].single;
      expect(current['readerNote'], saved['readerNote']);
      expect(current['content'], selected);
    });

    test('an unlocated selection never borrows the current reading position',
        () async {
      final request = initial()..remove('selectedCfi');
      request['currentCfi'] = 'another-page';
      final response = await call('POST', 'ai/chat/stream', body: request);
      expect(response, contains('event: done'));
      final first = await session();
      final unlocated = {...selection(), 'locator': ''};
      expect(first['messages'].first['selection'], unlocated);
      expect(first['messages'].last['selection'], unlocated);
      expect(first['messages'].last['citations'].single['locator'], isEmpty);
      final again = retry(first, 'retry-no-original-locator');
      again['currentCfi'] = cfi;
      expect(await call('POST', 'ai/chat/stream', body: again),
          contains('event: done'));
      final answer = (await session())['messages'].last;
      expect(answer['selection'], unlocated);
      expect(answer['citations'].single['locator'], isEmpty);
    });

    test('an edited branch keeps only its own unchanged versioned passage',
        () async {
      await call('POST', 'ai/chat/stream', body: initial());
      final before = await session();
      Document edit(String content,
          {String locator = cfi, bool attach = true}) {
        final next = {
          'role': 'user',
          'id': 'edited-question',
          'content': content
        };
        return {
          'submissionId': 'edit-the-selected-passage',
          'sessionId': sid,
          'bookKey': book,
          'fileSha256': sha,
          'revision': before['revision'],
          'messages': [next],
          'sessionWrite': {
            'id': sid,
            'bookKey': book,
            'revision': before['revision'],
            'editMessageId': question['id'],
            'continueFrom': 1,
            'messages': [...before['messages'], next],
          },
          if (attach) ...{
            'selectedText': selected,
            'selectedCfi': locator,
            'selectedChapter': chapter,
          }
        };
      }

      const changed = '修改了提问，删掉原文。';
      final kept = '「$selected」\n另问一个方面';
      await call('POST', 'ai/chat/stream', status: 409, body: edit(changed));
      await call('POST', 'ai/chat/stream',
          status: 409, body: edit(kept, locator: 'same-book-elsewhere'));
      expect(calls, hasLength(1));
      expect(await call('POST', 'ai/chat/stream', body: edit(kept)),
          contains('event: done'));
      final edited = await session();
      expect(edited['messages'][2]['selection'], selection());
      expect(edited['messages'][3]['selection'], selection());
      final without = edit(changed, attach: false);
      without['revision'] = edited['revision'];
      without['sessionWrite']['revision'] = edited['revision'];
      without['submissionId'] = 'edit-with-no-selection-left';
      without['sessionWrite']['messages'] = [
        ...edited['messages'],
        {'role': 'user', 'id': 'no-passage', 'content': changed}
      ];
      expect(await call('POST', 'ai/chat/stream', body: without),
          contains('event: done'));
      final clean = await session();
      expect(clean['messages'][4]['selection'], isNull);
      expect(clean['messages'].last['selection'], isNull);
      expect(clean['messages'].first['selection'], selection());
      expect(jsonEncode(calls.last), isNot(contains('完整末字')));
    });

    for (final length in [30, 261]) {
      test(
          'an old $length-character quote survives retry without guessing the edition',
          () async {
        final oldText = '书' * length;
        final msg = {...question, 'content': '「$oldText」\n原问题'};
        final data = initial();
        data['selectedText'] = oldText;
        data['messages'] = data['sessionWrite']['messages'] = [msg];
        await call('POST', 'ai/chat/stream', body: data);
        final db = app.db.db;
        final saved = db.select(
            'SELECT payload_json FROM ai_sessions WHERE session_id=?',
            [sid]).single;
        final raw = jsonDecode(saved['payload_json']);
        final meta = raw['_webMeta'] as List;
        meta.first.remove('_selection');
        meta.first.remove('_readingOrigin');
        if (length > 260) meta.last.remove('quotedSelection');
        db.execute('UPDATE ai_sessions SET payload_json=? WHERE session_id=?',
            [jsonEncode(raw), sid]);
        final old = await session();
        final result = await call('POST', 'ai/chat/stream', body: {
          ...retry(old, 'retry-an-older-selection'),
          'messages': [msg]
        });
        expect(result, contains('event: done'));
        expect(result, contains('"legacySelectionText":"$oldText"'));
        final latest = (await session())['messages'].last;
        expect(latest['selection'], isNull);
        expect(latest['citations'].single['locator'], cfi);
        expect(latest['citations'].single['chapter'], chapter);
        if (length > 260) {
          expect(latest['legacySelectionText'], oldText);
        } else {
          expect(latest['quotedSelection'], true);
          expect(latest['citations'].single['excerpt'], oldText);
        }
      });
    }

    test('a failed first request keeps its source on the unanswered question',
        () async {
      failNext = true;
      final result = await call('POST', 'ai/chat/stream', body: initial());
      expect(result, contains('event: error'));
      final failed = await session();
      expect(failed['messages'].single['selection'], selection());
      expect(
          await call('POST', 'ai/chat/stream',
              body: retry(failed, 'retry-unanswered-passage')),
          contains('event: done'));
      expect((await session())['messages'].last['selection'], selection());
      expect(jsonEncode(calls.last), isNot(contains('新草稿')));
    });

    test(
        'changed selection, second mark, location and wrong edition cannot append',
        () async {
      final original = await mark();
      for (final patch in [
        {
          'appendSelection': {
            'locator': cfi,
            'text': '${selected.substring(0, selected.length - 1)}错'
          }
        },
        {
          'appendSelection': {'locator': 'new-location', 'text': selected}
        },
        {'readerNote': '覆盖旧手记'},
        {'fileSha256': 'another-edition'},
        {'content': '改写原文'},
      ]) {
        await append(original, status: 409, patch: patch);
      }
      await mark(type: 'underline');
      await append(original, status: 409);
      final current = app.db.getNote(original['noteKey'])!.record;
      expect(current.readerNote, '原来的手记  ');
      expect(current.content, selected);
    });

    test(
        'a stale first selection cannot commit, then an edition swap preserves only the old source',
        () async {
      await call('POST', 'ai/chat/stream',
          status: 409, body: {...initial(), 'fileSha256': 'stale'});
      expect(calls, isEmpty);
      expect(jsonDecode(await call('GET', 'ai/sessions'))['sessions'], isEmpty);
      final original = await mark();
      await call('POST', 'ai/chat/stream', body: initial());
      final before = await session();
      app.db.db.execute(
          'UPDATE books SET file_sha256=? WHERE book_key=?', ['b' * 64, book]);
      await append(original, status: 409);
      final response = await call('POST', 'ai/chat/stream',
          body: retry(before, 'original-text-after-edition-changed'));
      expect(response, contains('event: done'));
      final answer = (await session())['messages'].last;
      expect(answer['selection'], selection());
      expect(answer['citations'].single['locator'], isEmpty);
      expect(app.db.getNote(original['noteKey'])!.record.readerNote, '原来的手记  ');
    });
  });
}
