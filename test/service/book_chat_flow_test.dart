import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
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
    final requests = <Map<String, dynamic>>[];
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join())
          as Map<String, dynamic>;
      requests.add(body);
      final output = requests.length == 1
          ? {
              'type': 'function_call',
              'id': 'fc_1',
              'call_id': 'call_1',
              'name': 'book_content_search',
              'arguments': jsonEncode({'bookId': book.id, 'keyword': 'Lin'})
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
        apiKeys: const [AiApiKey(id: 'local', key: 'fake')]);
    Prefs().saveAiProviders([service]);
    Prefs().selectedAiService = service.id;
    Prefs().enabledAiToolIds = ['book_content_search'];
    Prefs().autoChatTitles = false;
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
    expect(requests.first['input'].toString(), contains('bookId ${book.id}'));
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
  });
}
