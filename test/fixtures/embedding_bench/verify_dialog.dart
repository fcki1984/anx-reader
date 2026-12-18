import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/interactive_reply.dart';
import 'package:anx_reader/service/ai/langchain_ai_config.dart';
import 'package:anx_reader/service/ai/langchain_registry.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/tools/book_content_search_tool.dart';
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
import 'package:shared_preferences/shared_preferences.dart';

import 'sample_book.dart';

class _LocalBooks extends BooksRepository {
  _LocalBooks(this.book);
  final Book book;
  @override
  Future<Map<int, Book>> fetchByIds(Iterable<int> ids) async => {book.id: book};
}

class _NoPlayer extends Fake implements WidgetRef {}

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
    final oldCache = testCacheDirOverride;
    addTearDown(() async {
      HttpOverrides.global = oldOverrides;
      messenger.setMockMethodCallHandler(channel, null);
      documentPath = oldDocument;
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
      'adjacent_repeat'
    };
    if (!allowed.contains(fixture)) {
      throw ArgumentError(fixture);
    }
    final questions = writeAdjacentBook(book.fileFullPath, fixture: fixture);
    final rows = questions.map((r) => r[1]).toList();
    if (fixture != 'adjacent_repeat') {
      rows.addAll(['沈岳为什么退掉了返程车票？', '林桥的狗最后被谁收养了？']);
    }
    const m = LocalModel.e5;
    SharedPreferences.setMockInitialValues(
        {localSemanticKey: true, localModelKey: m.key, 'locale': 'zh-CN'});
    await Prefs().initPrefs();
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
    expect(job.done, questions.length * 3);
    final logfile = File(Platform.environment['EVIDENCE_OUTPUT']!);
    await logfile.create(exclusive: true);
    for (var id = 1; id <= rows.length; id++) {
      final q = rows[id - 1];
      if (q.isEmpty) continue;
      final sources = ChatBookSources(book.id);
      final tool = BookContentSearchTool(BookContentSearchRepository(
          ref: _NoPlayer(),
          booksRepository: _LocalBooks(book),
          sources: sources,
          readerQuery: q));
      final registry = LangchainAiRegistry(null, sources: sources);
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
              tools: [tool.tool],
              history: [],
              input: q,
              systemMessage: system,
              maxIterations: 5)
          .last
          .timeout(const Duration(minutes: 3));
      final parsed = parseReasoningContent(reply);
      final text =
          parsed.answerTimeline.map((e) => e.text ?? '').join('').trim();
      final nums = replyCitationNumbers(text).toList();
      final ids = <int, int?>{};
      for (final c in sources.evidence?.citations ?? <BookCitation>[]) {
        final p = await BookIndex.instance.resolve(book, c.locator, c.digest);
        expect(c.quote(p!), isNotEmpty);
        ids[c.number] = p.id;
      }
      final expected =
          id <= questions.length ? [id * 3 - 2, id * 3 - 1] : <int>[];
      final r = {
        'i': id,
        'expected': expected,
        'q': q,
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
