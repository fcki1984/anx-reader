import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/search/semantic_model.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/note_lookup.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:archive/archive.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

typedef _Map = Map<String, dynamic>;

void main() {
  late AnxCloudApp app;
  late Handler handle;
  late Map<String, String> browser, peer;
  late String endpoint;
  late List<_Map> web, main;
  late List<(_Map, String)> changes;
  late List<(String, _Map)> script;
  late FutureOr<void> Function() beforeTool;

  Future<Map<String, String>> visit(String name) async {
    final session =
        await app.auth.createWebSession(deviceName: name, userAgent: 'test');
    return {
      'cookie': app.auth
          .buildSetCookieHeader(session.sessionToken, isHttps: false)
          .split(';')
          .first,
      'x-anx-device': session.deviceId,
      'x-anx-client': 'web',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
  }

  Future<String> call(String method, String path, _Map body,
      {bool other = false, int status = 200}) async {
    final res = await handle(Request(
        method, Uri.parse('http://127.0.0.1/api/$path'),
        headers: other ? peer : browser, body: jsonEncode(body)));
    final text = await res.readAsString();
    expect(res.statusCode, status, reason: '$path $text');
    return text;
  }

  Future<void> choice(_Map data, {String? chat}) async {
    final key = chat == null ? 'tool-defaults-v1' : 'chat-tools-v1.$chat';
    final previous = changes.where((r) => r.$2 == key).lastOrNull?.$1;
    await call(
        'PATCH',
        'web/state',
        {
          'updates': [
            {
              'key': key,
              'previous': previous == null ? null : jsonEncode(previous),
              'value': jsonEncode(data)
            }
          ]
        },
        other: true);
    changes.add((data, key));
  }

  Future<_Map> question(String id,
      {String? book,
      String scope = 'general',
      String text = '查阅渡口的公开资料'}) async {
    final q = {
      if (book != null) 'bookKey': book,
      'messages': [
        {'role': 'user', 'id': 'q', 'content': text},
      ]
    };
    final res = jsonDecode(await call('PUT', 'ai/sessions/$id', q));
    return {...q, 'sessionId': id, 'revision': res['seq'], 'scope': scope};
  }

  Future<String> send(_Map q, {int status = 200}) =>
      call('POST', 'ai/chat/stream', q, status: status);
  Future<void> edition(String key, String paragraph) async {
    final epub = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="main.opf"/></rootfiles></container>',
      'main.opf':
          '<package><metadata/><manifest><item id="part" href="part.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="part"/></spine></package>',
      'part.xhtml': '<html><body><h1>第一章</h1><p>$paragraph</p></body></html>',
    }.entries) {
      epub.addFile(ArchiveFile.string(item.key, item.value));
    }
    final blob = await app.blobStore.putBytes(
        Uint8List.fromList(ZipEncoder().encode(epub)),
        kind: 'book',
        originalFileName: '$key.epub');
    app.db.registerBlob(blob);
    app.db.db.execute('''
      INSERT INTO books(book_key,title,author,file_md5,file_sha256,format,create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq,is_deleted)
      VALUES (?,?,?, ?,?,'epub','2025-03-01','','2025-03-02','','',1,?)
    ''', [key, '第$key册', '作者', blob.md5, blob.sha256, key == 'old' ? 1 : 0]);
  }

  Future<void> discussion(String book) async {
    final stamp = app.db.nextServerHlc(nodeId: 'fixture');
    await app.db.writeTxn(() {
      for (final part in {
        'reader': 'thought:v1:user:root',
        'assistant': 'thought:v1:ai:second:root',
        'bookmark': 'bookmark',
        'remark': 'highlight'
      }.entries) {
        app.db.upsertMergedNoteInTxn(
            SyncNoteRecord(
              noteKey: '$book-${part.key}',
              bookKey: book,
              cfi: 'epubcfi(/6/2[part]!/4/2/4/1:1)',
              type: part.value,
              content: '渡口摘录',
              chapter: '第一章',
              color: '66CCFF',
              styleHlc: stamp,
              readerNote: '${part.key}-$book',
              readerNoteHlc: stamp,
              createTimeIso: '2025-03-02',
              updateTimeIso: '2025-03-02',
              isDeleted: false,
              deleteHlc: stamp,
            ),
            sourceDevice: 'fixture');
      }
    });
  }

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('reader-search-scope-');
    app = AnxCloudApp(dataDir: dir.path);
    handle = app.buildHandler();
    final mock = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() async {
      await mock.close(force: true);
      await app.close();
      await dir.delete(recursive: true);
    });
    browser = await visit('first');
    peer = await visit('second');
    endpoint = 'http://127.0.0.1:${mock.port}/search';
    main = [];
    web = [];
    script = [];
    changes = [];
    beforeTool = () {};
    mock.listen((req) async {
      final result = req.response;
      final decoded = jsonDecode(await utf8.decoder.bind(req).join()) as _Map;
      if (req.uri.path == '/search') {
        web.add(decoded);
        result.headers.contentType = ContentType.json;
        result.write(jsonEncode({
          'results': [
            {
              'url': 'https://example.org/source',
              'title': '检索结果',
              'content': '合成公开片段'
            }
          ]
        }));
      } else {
        main.add(decoded);
        result.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        final _Map delta;
        if (script.isNotEmpty) {
          final (tool, args) = script.removeAt(0);
          await beforeTool();
          delta = {
            'tool_calls': [
              {
                'index': 0,
                'type': 'function',
                'id': 'turn-${main.length}',
                'function': {'name': tool, 'arguments': jsonEncode(args)}
              }
            ]
          };
        } else {
          delta = {'content': '合成回答'};
        }
        result.write('data: ${jsonEncode({
              'choices': [
                {
                  'index': 0,
                  'delta': delta,
                  'finish_reason':
                      delta.containsKey('tool_calls') ? 'tool_calls' : 'stop'
                }
              ]
            })}\n\ndata: [DONE]\n\n');
      }
      await result.close();
    });
    await call('PUT', 'services/config', {
      'ai': {
        'activeProviderId': 'main',
        'providers': [
          {
            'id': 'main',
            'name': '测试',
            'protocol': 'openai',
            'baseUrl': 'http://127.0.0.1:${mock.port}/v1',
            'model': 'main'
          }
        ]
      },
      'search': {'baseUrl': endpoint, 'apiKey': 'local-fixture-private'}
    });
  });
  test(
      'web default, override, old endpoint and hard block all precede dispatch',
      () async {
    final q = await question('direct');
    final turn = {...q, 'webSearch': endpoint};
    await send(turn, status: 409);
    await choice({'search_web': true});
    await choice({'search_web': false}, chat: 'direct');
    await send(turn, status: 409);
    await choice({'webSearch': endpoint}, chat: 'direct');
    await choice({'search_web': false});
    await send(turn, status: 409);
    await choice({});
    expect(main, isEmpty);
    script.add(('search_web', {'query': '渡口'}));
    final answer = await send(turn);
    expect(answer, contains('event: done'), reason: answer);
    expect(main, hasLength(2));
    expect(web, [
      {'query': '渡口', 'max_results': 5}
    ]);
    expect(jsonEncode(main), isNot(contains('local-fixture-private')));
    expect(jsonEncode(main.last), contains('合成公开片段'));
    expect(answer, contains('"executor":"main"'));
    expect(answer, contains('https://example.org/source'));
    await choice({'search_web': true});
    expect(
        await send({
          ...await question('local', text: '不要联网，请只看看我写的这句话'),
          'webSearch': endpoint
        }),
        contains('event: done'));
    expect(jsonEncode(main.last), isNot(contains('search_web')));
    expect(web, hasLength(1));
  });
  test('revocation on another browser wins between dispatch and a tool call',
      () async {
    await choice({'search_web': true});
    script.add(('search_web', {'query': '渡口'}));
    beforeTool = () async {
      await choice({'search_web': false});
      await choice({
        'search_web': true,
        'changes': {'search_web': 'new-grant'}
      });
    };
    final answer =
        await send({...await question('revoked'), 'webSearch': endpoint});
    expect(answer, contains('搜索权限已变化'), reason: answer);
    expect(main, hasLength(1));
    expect(web, isEmpty);
  });
  test(
      'scope does not grant data and stale book or note permissions cannot be reused',
      () async {
    await edition('A', '秘密甲处夏潮');
    await edition('B', '秘密乙处渡船');
    await discussion('A');
    await discussion('B');
    await app.fts.reindexLibrary();
    for (final scope in ['library', 'whole_book', 'notes']) {
      final q = await question('s-$scope',
          scope: scope, book: scope == 'library' ? null : 'A');
      for (final id in ['searchBook', 'searchNotes']) {
        await send({...q, id: true}, status: 409);
      }
      await send(q);
      expect(
          jsonEncode(main.last),
          isNot(matches(
              RegExp('秘密|reader-A|assistant-A|search_book|search_notes'))));
    }
    await choice({'search_book': true, 'search_notes': true});
    final q = await question('selected', book: 'A');
    await send({...q, 'searchBook': true, 'fileSha256': 'stale'}, status: 409);
    await send({
      ...q,
      'otherBooks': [
        {'bookKey': 'B', 'fileSha256': app.db.getBook('B')!.fileSha256}
      ]
    }, status: 400);
    await choice({'search_notes': false}, chat: 'selected');
    await send({...q, 'searchNotes': true}, status: 409);
    script.add(('search_book', {'bookKey': 'B', 'query': '渡船'}));
    final answer = await send({
      ...q,
      'searchBook': true,
      'otherBooks': [
        {'bookKey': 'B', 'fileSha256': app.db.getBook('B')!.fileSha256}
      ]
    });
    expect(answer, contains('event: done'), reason: answer);
    expect(jsonEncode(main.last), contains('秘密乙处'));
    expect(jsonEncode(main.last),
        isNot(matches(RegExp('秘密甲处|reader-B|assistant-B|search_notes'))));
  });
  test(
      'library notes attribute speakers and separate identical floor IDs at the same CFI',
      () async {
    for (final key in ['A', 'B', 'old']) {
      await edition(key, '渡口$key');
      await discussion(key);
    }
    final notes = NoteLookup.library(app.db, [], check: () {});
    final all = await notes.tool.invoke({});
    expect(all['total'], 8);
    expect(jsonEncode(all), isNot(contains('reader-old')));
    final thread = await notes.tool.invoke({'thread': 'B-reader'});
    expect(thread['notes'].map((row) => row['author']), ['读者想法', 'AI 回复']);
    expect(thread['notes'].every((row) => row['bookKey'] == 'B'), true);
    expect((await notes.tool.invoke({'kind': 'thoughts'}))['total'], 2);
    await choice({'search_notes': true});
    script.add(('search_notes', {'query': '渡口'}));
    final answer = await send(
        {...await question('notes', scope: 'library'), 'searchNotes': true});
    expect(answer, contains('event: done'), reason: answer);
    final prompt = jsonEncode(main.last);
    expect(prompt, contains('assistant-B'));
    expect(prompt, contains('reader-A'));
    expect(prompt, isNot(matches(RegExp('search_book|reader-old'))));
  });
  test(
      'an enabled model automatically supplies semantic-only and combined book results',
      () async {
    await edition('A', '下雨出门带一把伞防止淋湿。');
    final model = SemanticModel.bge.key;
    await app.fts.semantics.change('select', model);
    await app.fts.semantics.change('build', model);
    await app.fts.semantics.idle;
    expect(await app.fts.semantics.ready('A', model), true);
    await choice({'search_book': true});
    for (final mode in ['semantic', 'hybrid', 'library']) {
      if (mode == 'hybrid') await app.fts.indexBookIfNeeded('A');
      final library = mode == 'library';
      final q = await question(mode,
          book: library ? null : 'A',
          scope: library ? 'library' : 'whole_book');
      script.add(('search_book', {'query': '一把伞'}));
      final answer = await send({...q, 'searchBook': true});
      expect(answer, contains('event: done'), reason: answer);
      final tool = jsonDecode(main.last['messages'].last['content']);
      expect(tool['retrieval'], library ? 'hybrid' : mode,
          reason: '$mode: $tool');
      expect(tool['indexStatus'], 'ready');
      expect(tool['passages'].first['excerpt'], contains('防止淋湿'));
    }
  },
      skip: Platform.environment['ANX_LOCAL_MODELS_DIR'] == null
          ? 'Use the offline semantic fixture.'
          : false);
}
