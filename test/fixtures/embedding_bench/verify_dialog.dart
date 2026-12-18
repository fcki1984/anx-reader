import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/chapter_content_bridge.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/interactive_reply.dart';
import 'package:anx_reader/service/ai/langchain_ai_config.dart';
import 'package:anx_reader/service/ai/langchain_registry.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/book_content_search_tool.dart';
import 'package:anx_reader/service/ai/tools/notes_search_tool.dart';
import 'package:anx_reader/service/ai/tools/repository/book_content_search_repository.dart';
import 'package:anx_reader/service/ai/tools/repository/books_repository.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain/langchain.dart' show ChatMessage;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sample_book.dart';

class _LocalBooks extends BooksRepository {
  _LocalBooks(this.book);
  final Book book;
  @override
  Future<Map<int, Book>> fetchByIds(Iterable<int> ids) async => {book.id: book};
}

class _Reader extends Fake implements WidgetRef {
  final container = ProviderContainer();
  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

class _LoopbackOnly extends HttpOverrides {
  _LoopbackOnly(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..findProxy = (uri) {
          if (uri.host != '127.0.0.1' || uri.port != port) {
            throw StateError('Unexpected destination: $uri');
          }
          return 'DIRECT';
        };
}

// Explicit offline run only. A local OpenAI-compatible server must already
// be running on 127.0.0.1:18592. Responses are model decisions, so save
// the raw answer and resolved passage IDs for separate human review.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test("local book agent on original questions", () async {
    final dir = Directory.systemTemp.createTempSync('anx-offline-book-');
    final oldOverrides = HttpOverrides.current;
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final oldDocument = documentPath;
    final oldOverride = testDocumentsPathOverride;
    final oldCache = testCacheDirOverride;
    addTearDown(() async {
      HttpOverrides.global = oldOverrides;
      messenger.setMockMethodCallHandler(channel, null);
      documentPath = oldDocument;
      testDocumentsPathOverride = oldOverride;
      testCacheDirOverride = oldCache;
      await dir.delete(recursive: true);
    });
    HttpOverrides.global = _LoopbackOnly(18592);
    messenger.setMockMethodCallHandler(channel, (_) async => dir.path);
    documentPath = dir.path;
    testCacheDirOverride = dir;
    final book = Book.mock()
      ..filePath = 'sample.epub'
      ..title = '分章短篇';
    final fixture =
        Platform.environment['EVIDENCE_FIXTURE'] ?? 'adjacent_audit';
    const allowed = {
      'adjacent',
      'adjacent_unseen',
      'adjacent_confirmation',
      'adjacent_blind',
      'adjacent_audit',
      'adjacent_followup',
      'reading_dialog',
      'reading_retry',
      'adjacent_repeat'
    };
    if (!allowed.contains(fixture)) {
      throw ArgumentError(fixture);
    }
    final retry = fixture == 'reading_retry';
    final general = retry || fixture == 'reading_dialog';
    final multi = general && Platform.environment['EVIDENCE_TOOLS'] == 'reader';
    final reader = _Reader();
    addTearDown(reader.container.dispose);
    List<List<String>> read(String name) =>
        File('test/fixtures/embedding_bench/$name.tsv')
            .readAsLinesSync()
            .skip(1)
            .map((s) => s.split('\t'))
            .toList();
    final questions = retry
        ? read('reading_retry')
        : general
            ? [...read('reading_turns'), if (multi) ...read('reading_reader')]
            : writeAdjacentBook(book.fileFullPath, fixture: fixture);
    final chapters = general ? read('reading_dialog') : <List<String>>[];
    if (general) {
      writeEpub(
          book.fileFullPath,
          chapters
              .map((row) => '<h1>${row.first}</h1><p>${row.last}</p>')
              .join());
    }
    final rows = questions.map((r) => r[1]).toList();
    if (!general && fixture != 'adjacent_repeat') {
      rows.addAll(['沈岳为什么退掉了返程车票？', '林桥的狗最后被谁收养了？']);
    }
    const m = LocalModel.e5;
    SharedPreferences.setMockInitialValues(
        {localSemanticKey: true, localModelKey: m.key, 'locale': 'zh-CN'});
    await Prefs().initPrefs();
    if (multi) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      testDocumentsPathOverride = dir.path;
      await Directory('${dir.path}/databases').create();
      await DBHelper().initDB();
      addTearDown(DBHelper.close);
      book.id = await bookDao.save(book.copyWith(id: -1));
      await bookNoteDao.addThought(
          bookId: book.id,
          chapter: chapters[0].first,
          cfi: 'epubcfi(/6/2!/4/2/1:3)',
          content: '种植费用由各村分担',
          text: '我猜改种观赏花的提议通过了，得回去核实。');
      reader.read(currentReadingProvider.notifier).start(CurrentReadingState(
          book: book,
          percentage: .31,
          chapterTitle: chapters.first.first,
          chapterHref: 'c1'));
      reader.read(bookTocProvider.notifier).setToc([
        for (final (i, row) in chapters.indexed)
          TocItem.fromJson(
              {'id': i + 1, 'href': 'c${i + 1}', 'label': row.first})
      ]);
      reader.read(chapterContentBridgeProvider.notifier).state =
          ChapterContentHandlers(
              fetchCurrentChapter: ({maxCharacters}) async =>
                  chapters.first.last,
              fetchChapterByHref: (href, {maxCharacters}) async =>
                  chapters[int.parse(href.substring(1)) - 1].last);
    }
    final modelRoot = Platform.environment['ANX_TEST_MODELS']!;
    final install = ModelInstall(supportDirectory: () async => dir);
    await install.importFiles(m, [
      File('$modelRoot/e5/model.onnx'),
      File('$modelRoot/e5/tokenizer.json')
    ]);
    expect(await selectedLocalModel(), m);
    final job = LocalIndex.instance;
    addTearDown(job.dispose);
    expect(await job.start(book, m), isTrue);
    expect(job.done, general ? chapters.length : questions.length * 3);
    final history = <ChatMessage>[];
    final logfile = File(Platform.environment['EVIDENCE_OUTPUT']!);
    await logfile.create(exclusive: true);
    for (var id = 1; id <= rows.length; id++) {
      final q = rows[id - 1];
      if (q.isEmpty) continue;
      if (!general ||
          id == 1 ||
          questions[id - 1].first != questions[id - 2].first) {
        history.clear();
      }
      final sources = ChatBookSources(book.id);
      final tool = BookContentSearchTool(BookContentSearchRepository(
          ref: reader,
          booksRepository: _LocalBooks(book),
          sources: sources,
          readerQuery: q));
      final context =
          AiToolContext(ref: reader, sources: sources, readerQuery: q);
      final decisions = <bool>[];
      final tools = [
        tool.tool,
        if (multi) ...[
          ...AiToolRegistry.buildTools(context, [
            'current_book_toc',
            'chapter_content_by_href',
            'current_chapter_content'
          ]),
          NotesSearchTool(context.notesRepository, context: context,
              confirm: (_) async {
            final allowed = questions[id - 1].first == 'I';
            decisions.add(allowed);
            return allowed;
          }).tool
        ],
      ];
      final registry =
          LangchainAiRegistry(null, sources: sources, readerQuery: q);
      final system = registry.buildAgentSystemMessageForTest(
          isReading: true, showFollowUps: false);
      final model = registry
          .resolve(LangchainAiConfig(
              identifier: 'openai',
              model: 'qwen3',
              apiKey: 'local',
              baseUrl: 'http://127.0.0.1:18592/v1',
              temperature: 0,
              maxTokens: 400))
          .model;
      final runner = CancelableLangchainRunner();
      final reply = await runner
          .streamAgent(
              model: model,
              tools: tools,
              history: history,
              input: q,
              systemMessage: system,
              maxIterations: 5)
          .last
          .timeout(const Duration(minutes: 3));
      final parsed = parseReasoningContent(reply);
      final text =
          parsed.answerTimeline.map((e) => e.text ?? '').join('').trim();
      if (general) {
        history.addAll([ChatMessage.humanText(q), ChatMessage.ai(text)]);
      }
      if (multi) expect(reader.read(currentReadingProvider).percentage, .31);
      final nums = replyCitationNumbers(text).toList();
      final ids = <int, int?>{};
      for (final c in sources.evidence?.citations ?? <BookCitation>[]) {
        if (c.isNote) {
          expect(decisions, contains(true));
          ids[c.number] = 0;
          continue;
        }
        final p = await BookIndex.instance.resolve(book, c.locator, c.digest);
        expect(c.quote(p!), isNotEmpty);
        ids[c.number] = p.id;
      }
      final expected = general
          ? questions[id - 1]
              .last
              .split('+')
              .map(int.tryParse)
              .whereType<int>()
              .toList()
          : id <= questions.length
              ? [id * 3 - 2, id * 3 - 1]
              : <int>[];
      final r = {
        'i': id,
        'expected': expected,
        'q': q,
        if (multi) 'consent': decisions,
        'f': parsed.toolSteps.map((s) => [s.name, s.input, s.status]).toList(),
        'a': text,
        'numbers': nums,
        'cited': nums.map((n) => ids[n]).toList(),
        'retrieved': ids.values.toList(),
        'usage': runner.usage.toJson()
      };
      logfile.writeAsStringSync('${jsonEncode(r)}\n',
          mode: FileMode.append, flush: true);
      stdout.writeln('Question $id: ${r["cited"]} vs $expected');
    }
  }, timeout: const Timeout(Duration(minutes: 22)));
}
