import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/tools/base_tool.dart';
import 'package:anx_reader/service/ai/tools/create_book_note_tool.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/create_book_note_step_tile.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain/langchain.dart';
import 'package:langchain_openai/langchain_openai.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Tool extends RepositoryTool<JsonMap, String> {
  _Tool(this.behavior)
      : super(
            name: 'sample',
            description: 'Sample',
            inputJsonSchema: const {'type': 'object'});
  final String behavior;
  final started = Completer<void>();
  final waiting = Completer<String>();

  @override
  JsonMap parseInput(JsonMap json) {
    if (behavior == 'invalid') throw ArgumentError('secret input');
    return json;
  }

  @override
  FutureOr<String> run(JsonMap input) {
    if (!started.isCompleted) started.complete();
    if (behavior == 'failure') throw StateError('secret error');
    if (behavior == 'wait') return waiting.future;
    return 'secret output';
  }
}

class _Model extends BaseChatModel<ChatOpenAIOptions> {
  _Model({this.source}) : super(defaultOptions: const ChatOpenAIOptions());
  final Stream<ChatResult>? source;
  int calls = 0;
  bool closed = false;

  @override
  String get modelType => 'sample';
  @override
  void close() => closed = true;
  @override
  Future<ChatResult> invoke(PromptValue input, {ChatOpenAIOptions? options}) =>
      stream(input, options: options).last;
  @override
  Future<List<int>> tokenize(PromptValue promptValue,
          {ChatOpenAIOptions? options}) async =>
      [];
  @override
  Stream<ChatResult> stream(PromptValue input, {ChatOpenAIOptions? options}) {
    calls++;
    return source ??
        Stream.value(const ChatResult(
          id: 'turn',
          output: AIChatMessage(content: '', toolCalls: [
            AIChatMessageToolCall(
                id: 'call',
                name: 'sample',
                argumentsRaw: '{"text":"secret input"}',
                arguments: {'text': 'secret input'}),
          ]),
          finishReason: FinishReason.toolCalls,
          metadata: {},
          usage: LanguageModelUsage(),
        ));
  }
}

Stream<String> _run(
        CancelableLangchainRunner runner, _Model model, _Tool tool) =>
    runner.streamAgent(
        model: model,
        tools: [tool.tool],
        history: [],
        input: 'test',
        maxIterations: 5);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('finishing an earlier stream leaves its successor cancellable',
      () async {
    final runner = CancelableLangchainRunner();
    final first = StreamController<ChatResult>();
    final second = StreamController<ChatResult>();
    final prompt = PromptValue.chat([ChatMessage.humanText('test')]);
    final pending = runner
        .stream(model: _Model(source: first.stream), prompt: prompt)
        .drain<void>();
    final current = runner
        .stream(model: _Model(source: second.stream), prompt: prompt)
        .drain<void>();
    await first.close();
    await pending;
    expect(second.hasListener, isTrue);
    runner.cancel();
    await current.timeout(const Duration(seconds: 2));
    expect(second.hasListener, isFalse);
    await second.close();
  });

  for (final behavior in ['failure', 'invalid']) {
    test(
        '$behavior counts toward the consecutive failure limit and omits private logs',
        () async {
      final logs = <String>[];
      final subscription =
          AnxLog.log.onRecord.listen((record) => logs.add(record.message));
      addTearDown(subscription.cancel);
      final model = _Model();
      final result =
          await _run(CancelableLangchainRunner(), model, _Tool(behavior)).last;
      final parsed = parseReasoningContent(result);
      expect(model.calls, 3);
      expect(parsed.toolSteps.map((step) => step.status),
          ['failed', 'failed', 'failed']);
      await _Tool('ok').tool.invoke({'text': 'secret input'});
      expect(logs.join(), contains('sample'));
      expect(logs.join(), isNot(contains('secret')));
    });
  }

  test('cancelling while waiting for model closes the subscription and stream',
      () async {
    final listening = Completer<void>();
    final source =
        StreamController<ChatResult>(onListen: () => listening.complete());
    final runner = CancelableLangchainRunner();
    final model = _Model(source: source.stream);
    final done = _run(runner, model, _Tool('ok')).drain<void>();
    await listening.future;
    runner.cancel();
    await done.timeout(const Duration(seconds: 2));
    expect(source.hasListener, isFalse);
    expect(model.closed, isTrue);
    await source.close();
  });

  test('cancelling a tool wait prevents further model requests', () async {
    final runner = CancelableLangchainRunner();
    final model = _Model();
    final tool = _Tool('wait');
    final done = _run(runner, model, tool).drain<void>();
    await tool.started.future;
    runner.cancel();
    await done.timeout(const Duration(seconds: 2));
    tool.waiting.complete('late');
    await Future<void>.delayed(Duration.zero);
    expect(model.calls, 1);
    expect(model.closed, isTrue);
  });

  testWidgets(
      'confirmed notes append atomically and never inherit another book location',
      (tester) async {
    late WidgetRef ref;
    await tester.pumpWidget(
        ProviderScope(child: Consumer(builder: (context, widgetRef, child) {
      ref = widgetRef;
      return const SizedBox.shrink();
    })));
    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final root = await Directory.systemTemp.createTemp('anx_tool_notes_');
      try {
        testDocumentsPathOverride = root.path;
        testCacheDirOverride = root;
        await Directory('${root.path}/databases').create();
        await initBasePath();
        await DBHelper().initDB();
        final book = Book.mock().copyWith(id: -1, filePath: 'file/sample.epub');
        final file = File(book.fileFullPath);
        await file.create(recursive: true);
        await file.writeAsBytes([80, 75, 3, 4, 17, 18]);
        book.id = await bookDao.save(book);
        final other = Book.mock().copyWith(id: -1, title: 'Other');
        other.id = await bookDao.save(other);
        ref.read(currentReadingProvider.notifier).start(CurrentReadingState(
            book: book, cfi: 'anchor', chapterTitle: 'Chapter'));
        final tool = CreateBookNoteTool(ref);
        final draft = (await tool.run({'note': 'first'}))['draft'] as JsonMap;
        expect(await bookNoteDao.selectBookNotesByBookId(book.id), isEmpty);
        expect(await saveConfirmedBookNote(draft), isTrue);
        final original =
            (await bookNoteDao.selectBookNotesByBookId(book.id)).single;
        original.type = 'underline';
        original.content = 'handwritten';
        await bookNoteDao.updateBookNoteById(original);
        Prefs().saveAiConfig('openai', {'model': 'old', 'api_key': 'sample'});
        await Prefs().prefs.setString('readerTheme', 'night');
        final migrated = loadAiProviders().firstWhere((p) => p.id == 'openai');
        expect(migrated.availableModels, ['old']);
        expect(loadAiProviders().firstWhere((p) => p.id == 'openai'), migrated);
        final reloaded = await bookDao.selectBookById(book.id);
        expect(reloaded.readingPercentage, book.readingPercentage);
        expect(await File(reloaded.fileFullPath).readAsBytes(),
            [80, 75, 3, 4, 17, 18]);
        expect(Prefs().prefs.getString('readerTheme'), 'night');
        expect(
            (await bookNoteDao.selectBookNotesByBookId(book.id)).single.content,
            'handwritten');
        expect(await saveConfirmedBookNote(draft), isFalse);
        expect(await saveConfirmedBookNote({...draft, 'readerNote': 'forged'}),
            isFalse);
        final second = (await tool.run({'note': 'second'}))['draft'] as JsonMap;
        final third = (await tool.run({'note': 'third'}))['draft'] as JsonMap;
        // Both proposals refer to the same previous version. Only the first
        // may commit. The other needs a fresh review after the append.
        final results = await Future.wait([
          saveConfirmedBookNote(second),
          saveConfirmedBookNote(third),
        ]);
        expect(results, unorderedEquals([true, false]));
        final retry = (await tool
                .run({'note': results.first ? 'third' : 'second'}))['draft']
            as JsonMap;
        expect(await saveConfirmedBookNote(retry), isTrue);
        final note =
            (await bookNoteDao.selectBookNotesByBookId(book.id)).single;
        expect(note.readerNote!.split('\n\n---\n'),
            unorderedEquals(['first', 'second', 'third']));
        expect(note.type, 'underline');
        expect(note.content, 'handwritten');
        expect(note.createTime, original.createTime);
        final remote = (await tool
            .run({'bookId': other.id, 'note': 'other'}))['draft'] as JsonMap;
        expect(remote['bookTitle'], other.title);
        expect(remote['chapter'], isEmpty);
        expect(remote['cfi'], startsWith('ai-note:'));
        expect(remote['excerpt'], isNot('Chapter'));
        expect(await saveConfirmedBookNote({...draft, 'bookId': other.id}),
            isFalse);
        await expectLater(
            tool.run({'bookId': 'oops', 'note': 'wrong'}), throwsStateError);
        await bookDao.updateBook(other..isDeleted = true);
        expect(await saveConfirmedBookNote(remote), isFalse);
        expect(await bookNoteDao.selectBookNotesByBookId(other.id), isEmpty);
      } finally {
        await DBHelper.close();
        testDocumentsPathOverride = null;
        testCacheDirOverride = null;
        await root.delete(recursive: true);
      }
    });
    expect(tester.takeException(), isNull);
  });
}
