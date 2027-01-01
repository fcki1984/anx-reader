import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/reading_origin.dart';
import 'package:archive/archive.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'pdf_fixture.dart';

void main() {
  const sid = 'reading-origin';
  const cfi = 'epubcfi(/6/2[part]!/4/2/4/1:1)';
  const question = {'role': 'user', 'id': 'q1', 'content': '解释本章'};
  const moved = {
    'currentCfi': 'epubcfi(/6/4[next]!/4/2/4/1:1)',
    'chapterTitle': '现在的第二章',
    'chapterHref': 'next.xhtml',
    'chapterText': '新章不得进入旧问',
  };
  late AnxCloudApp app;
  late Handler handle;
  late Map<String, String> headers;
  late String book, sha, chatTarget;
  late List<Document> calls;
  late bool failNext;
  var attempt = 0;

  Future<String> call(String method, String path,
      {Document? body, int status = 200}) async {
    final res = await handle(Request(
        method, Uri.parse('http://localhost/api/$path'),
        headers: headers, body: body == null ? null : jsonEncode(body)));
    final raw = await res.readAsString();
    expect(res.statusCode, status, reason: '$path $raw');
    return raw;
  }

  Future<String> send(Document body, {int status = 200}) =>
      call('POST', 'ai/chat/stream', body: body, status: status);

  Future<Document> session() async =>
      jsonDecode(await call('GET', 'ai/sessions'))['sessions']
          .singleWhere((s) => s['id'] == sid);

  Document stored() => jsonDecode(app.db.db.select(
      'SELECT payload_json FROM ai_sessions WHERE session_id=?',
      [sid]).single['payload_json']);

  Future<void> upload(String name, List<int> bytes) async {
    final res = await handle(Request(
        'POST', Uri.parse('http://localhost/api/books/import'),
        headers: {...headers, 'x-filename': name}, body: bytes));
    expect(res.statusCode, 201);
    book = jsonDecode(await res.readAsString())['bookKey'];
    sha = app.db.getBook(book)!.fileSha256!;
  }

  Document origin() => {
        'bookKey': book,
        'fileSha256': sha,
        'scope': 'current_chapter',
        'currentCfi': cfi,
        'chapterTitle': '原问第一章',
        'chapterHref': 'part.xhtml',
      };

  Document request() => {
        ...origin(),
        'sessionId': sid,
        'submissionId': 'reading-question-${++attempt}',
        'messages': [question],
        'chapterText': '第一章当轮材料',
      };

  Document initial() => {
        ...request(),
        'sessionWrite': {
          'id': sid,
          'bookKey': book,
          'messages': [question]
        },
      };

  Document retry(Document saved, {String? answer}) => {
        ...request(),
        'revision': saved['revision'],
        'retryMessageId': answer ?? saved['messages'].last['id'],
      };

  Document edit(Document saved, {String source = 'q1', String id = 'q2'}) => {
        ...request(),
        'revision': saved['revision'],
        'sessionWrite': {
          'id': sid,
          'bookKey': book,
          'revision': saved['revision'],
          'editMessageId': source,
          'continueFrom': (saved['messages'] as List).length - 1,
          'messages': [
            ...saved['messages'],
            {'role': 'user', 'id': id, 'content': '修改后的问题'},
          ],
        },
      };

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('reader-origin-');
    app = AnxCloudApp(dataDir: dir.path);
    handle = app.buildHandler();
    final mock = await HttpServer.bind('127.0.0.1', 0);
    calls = [];
    failNext = false;
    addTearDown(() async {
      await mock.close(force: true);
      await app.close();
      await dir.delete(recursive: true);
    });
    mock.listen((req) async {
      calls.add(jsonDecode(await utf8.decoder.bind(req).join()));
      final res = req.response;
      if (failNext) {
        res.statusCode = 503;
        failNext = false;
      } else {
        res.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        res.write(
            'data: {"choices":[{"index":0,"delta":{"content":"合成答复"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n');
      }
      await res.close();
    });
    final credential =
        await app.auth.issueDeviceToken(deviceName: 'fixture', platform: 'web');
    headers = {
      'authorization': 'Bearer ${credential.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
    final base = 'http://127.0.0.1:${mock.port}/v1';
    chatTarget = jsonEncode(['local', 'fixture', base, 'openai']);
    await call('PUT', 'services/config', body: {
      'ai': {
        'activeProviderId': 'local',
        'providers': [
          {
            'id': 'local',
            'protocol': 'openai',
            'baseUrl': base,
            'model': 'fixture'
          }
        ]
      }
    });
    final epub = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="main.opf"/></rootfiles></container>',
      'main.opf': '<package><metadata><title>测试</title></metadata><manifest>'
          '<item id="part" href="part.xhtml" media-type="application/xhtml+xml"/>'
          '<item id="next" href="next.xhtml" media-type="application/xhtml+xml"/>'
          '</manifest><spine><itemref idref="part"/><itemref idref="next"/></spine></package>',
      'part.xhtml': '<html><body><h1>第一章</h1><p>原问工具查到的章节正文</p></body></html>',
      'next.xhtml': '<html><body><h1>第二章</h1><p>错误的工具章节</p></body></html>',
    }.entries) {
      epub.addFile(ArchiveFile.string(item.key, item.value));
    }
    await upload('book.epub', Uint8List.fromList(ZipEncoder().encode(epub)));
  });

  for (final startedWithReaderOutline in [true, false]) {
    test(
        'an outline change cannot replace the original auto chapter on a retry or fork ($startedWithReaderOutline)',
        () async {
      final key = 'epub-outline:${jsonEncode([book, sha])}';
      void change(String? name) {
        app.db.db.execute('DELETE FROM web_state WHERE state_key=?', [key]);
        if (name == null) return;
        final data = jsonEncode({
          'name': '目录',
          'rows': [
            {
              'label': '原问第一章',
              'href': 'part.xhtml',
              'position': cfi,
              'rank': 1,
              'fraction': 0
            },
            {'label': '下一章', 'href': name, 'rank': 1, 'fraction': 0.8}
          ]
        });
        app.db.db.execute(
            'INSERT INTO web_state(state_key,state_value,revision) VALUES(?,?,1)',
            [key, data]);
      }

      const next = 'epubcfi(/6/4!/4/2/1:0)';
      change(startedWithReaderOutline ? next : null);
      expect(await send(initial()..['outlineDigest'] = 'forged'),
          contains('event: done'));
      final saved = await session();
      final source = saved['messages'].first['readingOrigin'];
      expect(source['outlineDigest'], isNot('forged'));
      expect(source['outlineDigest'] != null, startedWithReaderOutline);
      change(startedWithReaderOutline ? 'epubcfi(/6/2!/4/6/1:0)' : next);
      for (final body in [
        retry(saved),
        edit(saved),
        {
          ...retry(saved),
          'scope': 'whole_book',
          'grants': ['current_chapter_content']
        }
      ]) {
        body['chapterText'] = '目录已变更，不能发送';
        expect(jsonDecode(await send(body, status: 409))['error'],
            'reading_outline_changed');
      }
      if (startedWithReaderOutline) {
        change(null);
        await send(retry(saved), status: 409);
      }
      expect(calls, hasLength(1));
      change(startedWithReaderOutline ? next : null);
      expect(await send(retry(saved)), contains('event: done'));
      expect(calls, hasLength(2));
    });
  }

  test(
      'the complete automatic chapter follows the model window and is not saved in history',
      () async {
    final text = '前文🌙' * 4800 + '完整末字';
    expect(
        await send(initial()..['chapterText'] = text), contains('event: done'));
    final usage = (await session())['messages'].last['usage'];
    expect(usage['chapterCharacters'], text.runes.length);
    expect(usage['attachedCharacters'], text.runes.length);
    expect(jsonEncode(calls.single), contains('完整末字'));
    expect(jsonEncode(stored()), isNot(contains('完整末字')));
  });

  test(
      'automatic material over the available window reports actual Unicode coverage',
      () async {
    final text = '长文本🌙' * 71000 + '窗口外的章节末尾';
    expect(
        await send(initial()..['chapterText'] = text), contains('event: done'));
    final usage = (await session())['messages'].last['usage'];
    expect(usage['chapterCharacters'], text.runes.length);
    final count = usage['attachedCharacters'] as int;
    expect(count, inInclusiveRange(6001, text.runes.length - 1));
    final input = (calls.single['messages'] as List).last['content'] as String;
    expect(input, contains('仅自动附上开头'));
    expect(
        input.endsWith(String.fromCharCodes(text.runes.take(count))), isTrue);
    expect(input, isNot(contains('窗口外的章节末尾')));
  });

  test(
      'automatic extraction failure is distinct from a short or missing passage',
      () async {
    expect(
        await send(initial()..['chapterText'] = ''), contains('event: done'));
    final usage = (await session())['messages'].last['usage'];
    expect(usage['chapterUnavailable'], isTrue);
    expect(jsonEncode(calls.single), contains('未能自动附上章节正文'));
  });

  test('only a verified book, file and position yield small question metadata',
      () {
    for (final patch in [
      {'bookKey': 'elsewhere'},
      {'fileSha256': ''},
      {'currentCfi': ' '},
      {'currentCfi': null, 'pdfImagePage': 0},
      {'currentCfi': null, 'pdfImagePage': 1.5},
    ]) {
      expect(ReadingOrigin.read({...origin(), ...patch}, book), isNull);
    }
    expect(
        ReadingOrigin.read({
          ...origin(),
          'image': 'unused',
          'chapterText': 'unused',
          'grants': ['unsafe']
        }, book),
        origin());
  });

  test(
      'origin survives a failed first answer, repeat, old client edit and clone',
      () async {
    failNext = true;
    final failed = await send(initial());
    expect(failed, contains('event: error'));
    final saved = await session();
    expect(saved['messages'].single['readingOrigin'], origin());
    expect(stored()['_webMeta'].single['_readingOrigin'], origin());
    expect(jsonEncode(stored()), isNot(contains('第一章当轮材料')));
    expect(jsonEncode(saved), isNot(contains('_readingOrigin')));
    expect(await send({...retry(saved), 'chapterText': '第一章重新读取'}),
        contains('event: done'));
    expect(jsonEncode(calls.last), contains('第一章重新读取'));
    final answered = await session();
    expect(answered['messages'].last['readingOrigin'], isNull);
    final raw = stored();
    final legacy =
        app.db.getAiHistoryBundle()['conversations'].single as Document;
    expect(jsonEncode(legacy), isNot(contains('readingOrigin')));
    final merged = ConversationCodec.mergeNative(raw, legacy);
    expect(ConversationCodec.web(merged, 5)['messages'].first['readingOrigin'],
        origin());
    final fake = {...origin(), ...moved};
    await call('PUT', 'ai/sessions/$sid', body: {
      ...answered,
      'customTitle': '改名',
      '_readingOrigin': fake,
      'messages': [
        for (final m in answered['messages']) {...m, 'readingOrigin': fake}
      ],
    });
    final current = await session();
    expect(current['messages'].first['readingOrigin'], origin());
    expect(current['messages'].last['readingOrigin'], isNull);
    final copy = jsonDecode(await call('POST', 'ai/sessions/$sid/clone',
        body: {'revision': current['revision'], 'tip': 1}))['session'];
    expect(copy['messages'].first['readingOrigin'], origin());
    expect(copy['messages'].last['readingOrigin'], isNull);
  });

  test('retry and edit never swap in material from a different chapter',
      () async {
    expect(await send(initial()), contains('event: done'));
    expect(jsonEncode(calls.single), contains('第一章当轮材料'));
    expect(jsonEncode(calls.single), contains('当前进度'));
    final answered = await session();
    final answerId = answered['messages'].last['id'] as String;
    for (final patch in [
      moved,
      {...moved, 'currentCfi': cfi},
      {'scope': 'whole_book', 'chapterText': '新章不得进入旧问'}
    ]) {
      final result =
          await send({...retry(await session(), answer: answerId), ...patch});
      expect(result, contains('event: done'));
      expect(jsonEncode(calls.last), isNot(contains('新章不得进入旧问')));
      expect(jsonEncode(calls.last), isNot(contains('当前进度')));
      expect((await session())['messages'].last['parent'], 0);
    }
    final result = await send({...edit(await session()), ...moved});
    expect(result, contains('event: done'));
    expect(jsonEncode(calls.last), isNot(contains('新章不得进入旧问')));
    expect(jsonEncode(calls.last), isNot(contains('当前进度')));
    final latest = (await session())['messages'] as List;
    expect(latest[latest.length - 2]['readingOrigin'], origin());
    expect(latest.first['readingOrigin'], origin());
  });

  test('old question without a location is never rebound by a stale tab',
      () async {
    final first = initial()..remove('currentCfi');
    first['sessionWrite']['messages'] = [
      {...question, 'readingOrigin': origin()}
    ];
    first['sessionWrite']['_readingOrigin'] = origin();
    expect(await send(first), contains('event: done'));
    final saved = await session();
    expect(saved['messages'].first['readingOrigin'], isNull);
    expect(
        await send({
          ...retry(saved),
          ...moved,
          'grants': ['current_chapter_content']
        }),
        contains('event: done'));
    expect(jsonEncode(calls.last), isNot(contains('新章不得进入旧问')));
    expect(jsonEncode(calls.last['tools']), isNot(contains('read_chapter')));
    expect(await send({...edit(await session()), ...moved}),
        contains('event: done'));
    expect(jsonEncode(calls.last), isNot(contains('新章不得进入旧问')));
    expect(jsonEncode(await session()), isNot(contains('readingOrigin')));
  });

  test(
      'new and edited questions reject stale editions, text-only retry works on replacement',
      () async {
    await send({...initial(), 'fileSha256': 'wrong'}, status: 409);
    expect(calls, isEmpty);
    expect(await send(initial()), contains('event: done'));
    final saved = await session();
    final replacement = 'b' * 64;
    app.db.db.execute(
        'UPDATE books SET file_sha256=? WHERE book_key=?', [replacement, book]);
    await send(edit(saved), status: 409);
    expect(calls, hasLength(1));
    expect(
        await send({
          ...retry(saved),
          'fileSha256': replacement,
          'grants': ['current_chapter_content']
        }),
        contains('event: done'));
    expect(jsonEncode(calls.last), isNot(contains('第一章当轮材料')));
    expect(jsonEncode(calls.last['tools']), isNot(contains('read_chapter')));
    expect(
        await send(
            {...edit(await session()), 'fileSha256': replacement, ...moved}),
        contains('event: done'));
    expect(jsonEncode(calls.last), isNot(contains('新章不得进入旧问')));
    final latest = (await session())['messages'];
    expect(latest.first['readingOrigin'], origin());
    expect(latest[latest.length - 2]['readingOrigin'], isNull);
  });

  for (final legacy in [true, false]) {
    test(
        'exact read-only retry uses the original chapter and live grants (legacy: $legacy)',
        () async {
      final first = initial();
      if (legacy) first.remove('currentCfi');
      expect(await send(first), contains('event: done'));
      final saved = await session();
      final previous = first['submissionId'];
      // Synthetic old receipt for an implicit read_chapter. Its private scope
      // is the only evidence of location in a pre-upgrade question.
      final sql = app.db.db;
      final data = jsonDecode(sql.select(
          'SELECT snapshot FROM ai_turns WHERE submission_id=?',
          [previous]).single['snapshot']) as Document;
      data['toolSteps'] = [
        {'status': 'failed', 'name': 'read_chapter'}
      ];
      final sealed = app.servicesConfig.vault.seal({
        'id': previous,
        'queries': [
          {
            'name': 'read_chapter',
            'args': {},
            'scope': jsonEncode([book, sha, cfi])
          }
        ],
      });
      sql.execute(
          'UPDATE ai_turns SET snapshot=?,retry_sealed=? WHERE submission_id=?',
          [jsonEncode(data), jsonEncode(sealed), previous]);
      Document resend() => {
            ...retry(saved),
            ...moved,
            'retryReadOnlyOf': previous,
          };
      expect(await send(resend()), contains('tool_access_changed'));
      expect(calls, hasLength(1));
      final result = await send({
        ...resend(),
        'grants': ['current_chapter_content']
      });
      expect(result, contains('event: done'), reason: result);
      expect(calls, hasLength(2));
      expect(jsonEncode(calls.last), contains('原问工具查到的章节正文'));
      expect(jsonEncode(calls.last), isNot(contains('错误的工具章节')));
      expect(jsonEncode(calls.last), isNot(contains('新章不得进入旧问')));
      expect((await session())['messages'].first['readingOrigin'],
          legacy ? null : origin());
    });
  }

  test(
      'two-request client saves the PDF page number without auto-resending its image',
      () async {
    await upload('book.pdf', pdfFixture());
    final saved = jsonDecode(await call('PUT', 'ai/sessions/$sid', body: {
      'bookKey': book,
      'messages': [question],
    }));
    final original = {
      'sessionId': sid,
      'revision': saved['seq'],
      'messages': [question],
      'bookKey': book,
      'fileSha256': sha,
      'scope': 'current_chapter',
      'chatTarget': chatTarget,
      'pdfImagePage': 2,
      'grants': ['chapter_content_by_href'],
    };
    expect(await send(original), contains('event: done'));
    expect(jsonEncode(calls.single), contains('data:image/jpeg;base64,'));
    final current = await session();
    expect(current['messages'].first['readingOrigin'], {
      'bookKey': book,
      'fileSha256': sha,
      'scope': 'current_chapter',
      'pdfImagePage': 2,
    });
    expect(jsonEncode(stored()), isNot(contains('base64')));
    expect(await send({...retry(current), ...moved}), contains('event: done'));
    expect(jsonEncode(calls.last), isNot(contains('data:image/')));
    expect(jsonEncode(calls.last), isNot(contains('中文检索第三节')));
    expect(jsonEncode(calls.last), isNot(contains('新章不得进入旧问')));
    final latest = await session();
    final explicit = {
      ...retry(latest),
      'chatTarget': chatTarget,
      'pdfImagePage': 2,
      'grants': ['chapter_content_by_href']
    };
    expect(await send(explicit), contains('bad_pdf_original'));
    await send({...edit(latest), 'chatTarget': chatTarget, 'pdfImagePage': 2},
        status: 409);
    expect(calls, hasLength(2));
    // A book-level chat may have no viewing position. Retain the original
    // page as provenance, without manufacturing a CFI or reusing its grant.
    expect(await send({...edit(latest), 'scope': 'whole_book'}),
        contains('event: done'));
    final edited = (await session())['messages'] as List;
    expect(edited[edited.length - 2]['readingOrigin'], {
      'bookKey': book,
      'fileSha256': sha,
      'scope': 'whole_book',
      'pdfImagePage': 2,
    });
    expect(jsonEncode(calls.last), isNot(contains('data:image/')));
  },
      skip: Platform.environment['ANX_PDF_TEST'] == '1'
          ? false
          : 'Poppler tools required');

  test('original uploaded image is independent and requires a fresh send flag',
      () async {
    final first = initial();
    const png =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIW2P4//8/AwAI/AL+KDv9AAAAAElFTkSuQmCC';
    first['sessionWrite']['messages'] = [
      {...question, 'upload': png}
    ];
    expect(await send({...first, 'sendImage': true}), contains('event: done'));
    expect(jsonEncode(calls.single), contains('data:image/png;base64,'));
    expect(await send(retry(await session())), contains('event: done'));
    expect(jsonEncode(calls.last), isNot(contains('data:image/')));
    expect(await send({...retry(await session()), 'sendImage': true}),
        contains('event: done'));
    expect(jsonEncode(calls.last), contains('data:image/png;base64,'));
    expect((await session())['messages'].first['readingOrigin'], origin());
  });

  test(
      'an explicitly requested PDF image cannot turn into text from the viewing page',
      () async {
    await upload('book.pdf', pdfFixture());
    final first = initial()
      ..remove('chapterHref')
      ..remove('chapterText')
      ..addAll({
        'currentCfi': 'epubcfi(/6/6)',
        'chapterTitle': '第 3 页',
        'pdfImagePage': 2,
        'chatTarget': chatTarget,
        'grants': ['chapter_content_by_href'],
      });
    expect(await send(first), contains('event: done'));
    final saved = await session();
    final source = saved['messages'].first['readingOrigin'];
    expect(source['currentCfi'], 'epubcfi(/6/6)');
    expect(source['pdfImagePage'], 2);
    expect(jsonEncode(calls.single), contains('data:image/jpeg;base64,'));
    Future<void> check(Document body) async {
      body
        ..remove('chapterHref')
        ..addAll({
          'currentCfi': 'epubcfi(/6/6)',
          'chapterTitle': '第 3 页',
          'chapterText': '第三页不得补入第二页',
          'chatTarget': chatTarget,
          'grants': ['chapter_content_by_href'],
        });
      final before = calls.length;
      expect(await send(body), contains('event: done'));
      expect(calls, hasLength(before + 1));
      expect(jsonEncode(calls.last), isNot(contains('第三页不得补入第二页')));
      expect(jsonEncode(calls.last), isNot(contains('data:image/')));
    }

    await check(retry(saved));
    await check(edit(await session()));
    await check(retry(await session()));
    await check(edit(await session(), source: 'q2', id: 'q3'));
    await check(retry(await session()));
    final latest = await session();
    final copy = jsonDecode(await call('POST', 'ai/sessions/$sid/clone', body: {
      'revision': latest['revision'],
      'tip': latest['activeTip']
    }))['session'];
    await check(retry(copy)..['sessionId'] = copy['id']);
    for (final item in [latest, copy]) {
      final questions =
          (item['messages'] as List).where((m) => m['role'] == 'user');
      expect(questions.map((m) => m['id']), ['q1', 'q2', 'q3']);
      expect(questions.map((m) => m['readingOrigin']), everyElement(source));
    }
    // Neither the stored page number nor a matching request grants a resend.
    expect(
        await send({
          ...retry(latest),
          'chatTarget': chatTarget,
          'pdfImagePage': 2,
          'grants': ['chapter_content_by_href'],
        }),
        contains('bad_pdf_original'));
    expect(calls, hasLength(7));
  },
      skip: Platform.environment['ANX_PDF_TEST'] == '1'
          ? false
          : 'Poppler tools required');

  test('two turns and a fork retain independent positions on their questions',
      () async {
    expect(await send(initial()), contains('event: done'));
    final first = await session();
    const next = {'role': 'user', 'id': 'q-other', 'content': '解释下一章'};
    expect(
        await send({
          ...request(),
          ...moved,
          'revision': first['revision'],
          'messages': [next],
          'sessionWrite': {
            'id': sid,
            'bookKey': book,
            'revision': first['revision'],
            'messages': [...first['messages'], next]
          },
        }),
        contains('event: done'));
    expect(jsonEncode(calls.last), contains('新章不得进入旧问'));
    final both = await session();
    final expected = {...origin(), ...moved}..remove('chapterText');
    expect(both['messages'][2]['readingOrigin'], expected);
    final ask = retry(both, answer: first['messages'][1]['id']);
    expect(await send(ask), contains('event: done'));
    expect(jsonEncode(calls.last), contains('第一章当轮材料'));
    expect(jsonEncode(calls.last), isNot(contains('新章不得进入旧问')));
    final fork = await session();
    final copied = jsonDecode(await call('POST', 'ai/sessions/$sid/clone',
        body: {'revision': fork['revision'], 'tip': 3}))['session'];
    for (final item in [fork, copied]) {
      final messages = item['messages'] as List;
      expect(messages.first['readingOrigin'], origin());
      expect(messages[2]['readingOrigin'], expected);
      expect(messages.last['parent'], 0);
      expect(messages.where((m) => m['readingOrigin'] != null), hasLength(2));
    }
  });
}
