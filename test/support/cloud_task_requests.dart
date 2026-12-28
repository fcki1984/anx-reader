import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/service/ai/follow_up_suggestions.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/service/ai/search/delegated_search_tool.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/repository/books_repository.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';

import '../fixtures/embedding_bench/sample_book.dart';

class _Library extends BooksRepository {
  _Library(this.book);
  final Book book;
  @override
  Future<Map<int, Book>> fetchByIds(Iterable<int> ids) async =>
      {if (ids.contains(book.id)) book.id: book};
}

class _NoPlayer extends Fake implements WidgetRef {}

class _BookContext extends AiToolContext {
  _BookContext(this.book)
      : super(
            ref: _NoPlayer(),
            sources: ChatBookSources(book.id),
            sessionId: 'agent');
  final Book book;
  @override
  BooksRepository get booksRepository => _Library(book);
}

// Each response is accepted only by the intended consumer. A request using
// the right model but skipping its actual workflow would not pass this test.
const taskReplies = [
  '{"select":[1]}',
  '{"select":[1]}',
  '["What happens next?"]',
  '{"selected":[]}',
  '{"notes":[{"turn":1,"kind":"source","text":"Earlier note"}]}',
];

Future<void> exerciseCloudTasks(AiProvider chat) async {
  final session = SessionTools('agent');
  addTearDown(SearchAgent.delegates.dispose);
  expect(session.web, isFalse);
  final book = Book.mock().copyWith(id: 37, filePath: 'handbook.epub');
  writeEpub(book.fileFullPath, '<h1>第一章</h1><p>水位越过警戒线时，应立即撤离至东侧高地。</p>');
  await BookIndex.instance.ensure(book);
  final context = _BookContext(book);
  Prefs().enabledAiToolIds = ['book_content_search'];
  final local = await DelegatedSearchTool(context, SearchAgent.book)
      .run({'keyword': '警戒线'});
  expect(jsonEncode(local['results']), contains('东侧高地'));
  expect(context.sources!.evidence!.citations, hasLength(1));

  final lookup = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => lookup.close(force: true));
  var queries = 0;
  lookup.listen((req) async {
    expect(req.uri.path, '/search');
    final body = jsonDecode(await utf8.decoder.bind(req).join());
    expect(body['query'], 'public tides');
    queries++;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode({
      'results': [
        {
          'url': 'https://example.invalid/tides',
          'title': 'Tides',
          'content': 'High tide at 8.'
        }
      ]
    }));
    await req.response.close();
  });
  expect(
      await TavilySettings(
              enabled: true, url: 'http://127.0.0.1:${lookup.port}/search')
          .save(),
      isTrue);
  expect(session.web, isFalse);
  await session.setWeb(true);
  final web = await DelegatedSearchTool(context, SearchAgent.web)
      .run({'query': 'public tides'});
  expect(jsonEncode(web['results']), contains('High tide at 8.'));
  expect(queries, 1);
  await session.setWeb(false);
  await const TavilySettings().save();

  await setAiRoute(AiScenario.followUp, cloudOptionalRoute('followUp'));
  final suggestions = FollowUpSuggestions();
  await suggestions.generate('agent', 'What is the warning?', 'Move uphill.',
      route: getAiRoute(AiScenario.followUp)!, onReady: () {});
  expect(
      suggestions.forAnswer('agent', 'Move uphill.'), ['What happens next?']);
  await MemoryBackground.configure(MemoryBackground.route, enabled: true);
  await MemoryBackground.schedule('agent', [
    ChatMessage.humanText('I prefer concise explanations.'),
    ChatMessage.ai('Understood.'),
  ]);
  expect(MemoryBackground.lastCheck?.result, MemoryCheckResult.noNew);
  await const CompactionOptions(enabled: true, recent: 1).save();
  final notes = ConversationCompaction('agent', chat, [
    ChatMessage.humanText('Earlier exchange'),
    ChatMessage.ai('Text that can be shortened. ' * 60),
    ChatMessage.humanText('Current exchange'),
    ChatMessage.ai('Keep this reply.'),
  ]);
  expect(await notes.compact(current: () => true), isTrue,
      reason: notes.lastFailure?.name);
  expect(notes.saved?.notes.single.text, 'Earlier note');
}
