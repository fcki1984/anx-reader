import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'dart:async';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/service/ai/reading_memory.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LocalRef extends Fake implements WidgetRef {
  final container = ProviderContainer();

  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

void main() {
  test(
      'book chat calls the local search tool, preserves the source and resumes after reopening',
      () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final root = await Directory.systemTemp.createTemp('reader-chat-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await root.delete(recursive: true);
    });
    final book = Book.mock()
        .copyWith(id: -1, title: 'The ferry', filePath: 'ferry.epub');
    final archive = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf':
          '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/></spine></package>',
      'a.xhtml':
          '<html><body><h1>Winter</h1><p>Lin died in the village in winter.</p></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(item.key, item.value));
    }
    await File(book.fileFullPath).writeAsBytes(ZipEncoder().encode(archive));
    book.id = await bookDao.save(book);
    final children = <Map>[];
    final requests = <Map<String, dynamic>>[];
    final deleting = Completer<void>();
    final replyLate = Completer<void>();
    final pause = Completer<void>();
    final reached = Completer<void>();
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join())
          as Map<String, dynamic>;
      if (body['model'] == 'child') {
        children.add(body);
        request.response.write(jsonEncode({
          'status': 'completed',
          'output': [
            {
              'type': 'message',
              'role': 'assistant',
              'content': [
                {'type': 'output_text', 'text': '{"select":[1]}'}
              ]
            }
          ]
        }));
        await request.response.close();
        return;
      }
      requests.add(body);
      if (requests.length == 5) {
        reached.complete();
        await pause.future;
      }
      if (requests.length == 8) {
        deleting.complete();
        await replyLate.future;
      }
      final output = requests.length == 1
          ? {
              'type': 'function_call',
              'id': 'fc_1',
              'call_id': 'call_1',
              'name': 'book_content_search',
              'arguments': jsonEncode({'keyword': 'Lin'})
            }
          : {
              'type': 'message',
              'role': 'assistant',
              'content': [
                {
                  'type': 'output_text',
                  'text': requests.length == 2 ? 'Yes [1].' : 'In winter.'
                }
              ]
            };
      request.response.write(jsonEncode({
        'status': 'completed',
        'output': [output]
      }));
      await request.response.close();
    });
    final service = AiProvider(
        id: 'fixture',
        title: 'Local fixture',
        url: 'http://127.0.0.1:${server.port}/v1/responses',
        protocol: AiProtocol.responses,
        model: 'text',
        models: ['child'],
        apiKeys: const [AiApiKey(id: 'local', key: 'fake')]);
    Prefs().saveAiProviders([service]);
    Prefs().selectedAiService = service.id;
    await SearchAgent.book
        .select(AiRoute(providerId: service.id, model: 'child'));
    addTearDown(SearchAgent.delegates.dispose);
    Prefs().enabledAiToolIds = ['book_content_search'];
    Prefs().autoChatTitles = false;
    const preference =
        PersonalMemory('9001', 'memory-only-parent', ['Lin'], true, 'book');
    await preference.save();
    final first = _LocalRef();
    addTearDown(first.container.dispose);
    final route = AiRoute(providerId: service.id, model: service.model);
    await first.read(aiChatProvider.future);
    final chat = first.read(aiChatProvider.notifier);
    await chat
        .sendMessageStream('Does Lin die?', first, false,
            scenario: AiScenario.chat,
            route: route,
            bookId: book.id,
            bookTitle: book.title)
        .drain<void>();
    expect(requests, hasLength(2));
    expect(requests.first.toString(), contains(preference.text));
    expect(children.single.toString(), isNot(contains(preference.text)));
    expect(PersonalMemory.all().single.text, preference.text);
    await preference.forget();
    expect(children.single['tools'], isNull);
    expect(jsonEncode(children), contains('Lin died in the village'));
    expect(jsonEncode(children), isNot(contains('Does Lin die?')));
    expect(requests.first['instructions'], contains('bookId ${book.id}'));
    expect(
        requests.last['input'].toString(), contains('Lin died in the village'));
    final saved = (await AiHistoryStore.readHistory()).single;
    expect(saved.completed, isTrue);
    expect(saved.bookId, book.id);
    final source = saved.evidence[1]!.citations.single;
    final passage =
        await BookIndex.instance.resolve(book, source.locator, source.digest);
    expect(source.quote(passage!), contains('in winter'));
    final second = _LocalRef();
    addTearDown(second.container.dispose);
    await second.read(aiChatProvider.future);
    final next = second.read(aiChatProvider.notifier)..loadHistoryEntry(saved);
    await next
        .sendMessageStream('When?', second, false,
            scenario: AiScenario.chat,
            route: route,
            bookId: book.id,
            bookTitle: book.title)
        .drain<void>();
    final revised = (await AiHistoryStore.readHistory()).single;
    expect(revised.id, saved.id);
    expect(revised.messages, hasLength(4));
    expect(revised.evidence[1]!.citations.single.digest, source.digest);
    expect(requests.last['input'].toString(), contains('Does Lin die?'));

    // The first window stayed open while another device continued the chat.
    // Refresh it just as Sync v2 does after applying the merged transcript.
    await first.read(aiHistoryProvider.notifier).refresh();
    await chat.startReply(
        chat.sendMessageStream('Which village?', first, false,
            scenario: AiScenario.chat, route: route, bookId: book.id),
        route);
    final continued = (await AiHistoryStore.readHistory()).single;
    expect(continued.messages, hasLength(6));
    expect(continued.messages.take(4), revised.messages);
    expect(continued.sentAt[2], revised.sentAt[2]);
    expect(continued.evidence[1]!.citations.single.digest, source.digest);
    expect(requests.last['input'].toString(), contains('When?'));

    final memory = PersonalMemory(
        '123', 'Private reading habit', ['winter'], true, 'book');
    await memory.save();
    expect((await Prefs().buildPrefsBackupMap()).toString(),
        isNot(contains(memory.text)));
    expect(PersonalMemory.relevant('summer', null), isEmpty);
    expect(PersonalMemory.relevant('Winter', null).single.text, memory.text);
    chat.clear();
    const method = 'Quote character actions first';
    await Prefs().prefs.setString('localReadingSkill.library',
        jsonEncode({'current': method, 'enabled': true, 'previous': null}));
    const privateText = 'My one-turn reading of the story';
    final thought = await bookNoteDao.addThought(
        bookId: book.id,
        cfi: 'epubcfi(/6/2!/4/2:5)',
        content: 'a private excerpt',
        chapter: 'Winter',
        text: privateText);
    await ReadingMemory.save(book, thought, 'private_label');
    final legacy = (await ReadingMemory.list(book)).single;
    final waiting = chat.startReply(
        chat.sendMessageStream('Describe the ferry', first, false,
            memoryBook: book,
            selectedMemories: {legacy.token},
            scenario: AiScenario.chat,
            route: route,
            bookId: book.id,
            bookTitle: book.title),
        route);
    await reached.future.timeout(const Duration(seconds: 5));
    final backgroundId = chat.currentSessionId;
    expect(chat.isReplying, isTrue);
    chat.clear();
    expect(chat.isReplying, isFalse);
    expect(requests.last['input'].toString(), contains('Describe the ferry'));
    expect(requests.last.toString(), contains(privateText));
    expect(requests.last.toString(), isNot(contains('private_label')));
    expect(requests.last.toString(), isNot(contains('a private excerpt')));
    expect(requests.last.toString(), isNot(contains(method)));
    expect(requests.last['input'].toString(), isNot(contains('Does Lin die?')));
    await chat.startReply(
        chat.sendMessageStream('Winter', first, false,
            scenario: AiScenario.chat, route: route),
        route);
    final freeId = chat.currentSessionId;
    expect(requests.last['input'].toString(), contains(memory.text));
    expect(chat.usedMemories, {memory.id});
    expect(requests.last.toString(), isNot(contains(method)));
    pause.complete();
    await waiting;
    expect(chat.currentSessionId, freeId);
    final records = await AiHistoryStore.readHistory();
    final background = records.singleWhere((e) => e.id == backgroundId);
    expect(background.completed, isTrue);
    expect(background.toJson().toString(), isNot(contains(method)));
    expect(background.toJson().toString(), isNot(contains(privateText)));
    expect(background.messages, hasLength(2));
    expect(background.messages.first.contentAsString, 'Describe the ferry');
    final free = records.singleWhere((e) => e.id == freeId);
    expect(free.bookId, isNull);
    expect(free.toJson().toString(), isNot(contains(memory.text)));
    await memory.forget();
    expect(PersonalMemory.relevant('winter', null), isEmpty);

    chat.loadHistoryEntry(background);
    await chat.startReply(
        chat.sendMessageStream('What else?', first, false,
            scenario: AiScenario.chat, route: route, bookId: book.id),
        route);
    final latest =
        first.read(aiHistoryProvider.notifier).findById(background.id)!;
    expect(latest.bookId, book.id);
    expect(latest.messages, hasLength(4));
    expect(requests.last.toString(), isNot(contains(privateText)));
    expect(PersonalMemory.all(), isEmpty);
    expect((await AiHistoryStore.readHistory()).length, 3);
    chat.clear();
    final pending = chat.startReply(
        chat.sendMessageStream('Discard', first, false,
            scenario: AiScenario.chat, route: route),
        route);
    await deleting.future.timeout(const Duration(seconds: 5));
    final deletedId = chat.currentSessionId!;
    chat.markSessionDeleted(deletedId);
    chat.clear();
    await first.read(aiHistoryProvider.notifier).remove(deletedId);
    replyLate.complete();
    await pending.timeout(const Duration(seconds: 5));
    expect((await AiHistoryStore.readHistory()).where((e) => e.id == deletedId),
        isEmpty);
    expect(chat.currentSessionId, isNull);
  });
}
