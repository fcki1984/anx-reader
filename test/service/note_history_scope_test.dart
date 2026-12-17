import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/notes_search_tool.dart';
import 'package:anx_reader/service/ai/tools/reading_history_tool.dart';
import 'package:anx_reader/service/ai/tools/repository/notes_repository.dart';
import 'package:anx_reader/service/ai/tools/repository/reading_history_repository.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Ref extends Fake implements WidgetRef {}

class _LocalRef extends Fake implements WidgetRef {
  final container = ProviderContainer();
  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late int a, b;
  const sessionId = 'note-test';
  const cfi = 'epubcfi(/6/4!/4/2:5)';
  final time = DateTime(2026, 2, 1, 21, 20);

  AiToolContext context(int? id,
          {String query = '查找同词', bool discussion = false}) =>
      AiToolContext(
          ref: _Ref(),
          sessionId: sessionId,
          readerQuery: query,
          sources: id == null ? null : ChatBookSources(id),
          discussion: discussion);
  NotesSearchTool notes(AiToolContext ctx,
          {Future<bool> Function(Book?)? confirm}) =>
      NotesSearchTool(const NotesRepository(),
          context: ctx,
          confirm: confirm ?? (_) async => fail('Unexpected consent request'));
  ReadingHistoryTool history(AiToolContext ctx) =>
      ReadingHistoryTool(const ReadingHistoryRepository(), context: ctx);
  Future<BookNote> post(int id, String text,
          {BookNote? parent, bool ai = false}) =>
      bookNoteDao.addThought(
          bookId: id,
          chapter: '第三章',
          cfi: cfi,
          content: '水尺上挂着一根草。',
          text: text,
          ai: ai,
          replyTo: parent?.thoughtId);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('book-scope-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    Future<int> seed(String n) async {
      final id = await bookDao.save(Book.mock()
          .copyWith(id: -1, title: '同名', author: '同作者', filePath: '$n.epub'));
      await bookNoteDao.save(BookNote(
          bookId: id,
          content: '同词 $n',
          cfi: cfi,
          chapter: '第一章',
          type: 'highlight',
          color: 'green',
          updateTime: time));
      await readingTimeDao.insertReadingSession(
          bookId: id, readingTime: 60, startedAt: time);
      return id;
    }

    a = await seed('a');
    b = await seed('b');
    await readingTimeDao.insertReadingSession(
        bookId: a,
        readingTime: 62,
        startedAt: time.add(const Duration(days: 1)));
    await bookNoteDao.save(BookNote(
        bookId: a,
        content: '摘录',
        readerNote: '旧批注',
        cfi: 'old',
        chapter: '第三章',
        type: 'underline',
        color: 'green',
        updateTime: time));
  });

  tearDownAll(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  test(
      'registered tools respect book_id and legacy bookId for identical titles and terms',
      () async {
    expect(a, isNot(b));
    final ctx = context(null);
    final lookup = notesSearchToolDefinition.build(ctx);
    final times = readingHistoryToolDefinition.build(ctx);
    for (final key in ['book_id', 'bookId']) {
      final args = {key: a, 'to': '2026-02-01'};
      final notesResponse = jsonDecode(await lookup.invoke(
          lookup.getInputFromJson({...args, 'keyword': '同词'})) as String);
      final historyResponse = jsonDecode(
          await times.invoke(times.getInputFromJson(args)) as String);
      expect(notesResponse['data']['results'].single['bookId'], a);
      expect(notesResponse['data']['results'].single['content'], '同词 a');
      expect(historyResponse['data']['records'].single['bookId'], a);
      expect(historyResponse['data']['totalSeconds'], 60);
    }
  });

  test('empty, conflicting or unknown targets never widen a query', () async {
    final ctx = context(null, query: '这本书呢？');
    final n = notes(ctx), h = history(ctx);
    for (final args in [
      {'book_id': a, 'bookId': b},
      {'book_id': a, 'bookId': a.toDouble()},
      {'book_id': null},
      {'bookId': 0},
      {'book_id': a, 'scope': 'library'},
      {'bookID': a},
      {'from': '2026-02-31'},
    ]) {
      expect(() => n.parseInput(args), throwsFormatException);
      expect(() => h.parseInput(args), throwsFormatException);
    }
    for (final args in <Map<String, dynamic>>[
      {},
      {'book_id': a}
    ]) {
      await expectLater(n.run(n.parseInput(args)), throwsStateError);
      await expectLater(h.run(h.parseInput(args)), throwsStateError);
    }
    final mismatch = notes(context(a, query: '查《另一册》的笔记'));
    await expectLater(mismatch.run(mismatch.parseInput({})), throwsStateError);
    final ambiguous = notes(context(null, query: '找《同名》的笔记'));
    await expectLater(
        ambiguous.run(ambiguous.parseInput({'book_id': a})), throwsStateError);
    final exact = notes(context(null, query: '找《同名》 #$a 的笔记'));
    expect(
        (await exact
            .run(exact.parseInput({'book_id': a, 'keyword': '同词'})))['total'],
        1);
    final unknown = notes(context(null));
    await expectLater(
        unknown.run(unknown.parseInput({'book_id': 999999})), throwsStateError);
  });

  test(
      'book attachment and discussion are enforced independently of model arguments',
      () async {
    for (final ctx in [
      context(a),
      context(a, query: '整理本书的全部笔记'),
      context(a, query: '只看本书，别查其他书'),
      context(a, query: '查找“跨书”一词'),
      context(a, query: '请跨书搜索', discussion: true),
    ]) {
      final n = notes(ctx), h = history(ctx);
      for (final args in [
        {'book_id': b},
        {'scope': 'library'}
      ]) {
        await expectLater(n.run(n.parseInput(args)), throwsStateError);
        await expectLater(h.run(h.parseInput(args)), throwsStateError);
      }
      final data = await n.run(n.parseInput({'keyword': '同词'}));
      expect(data['results'].single['bookId'], a);
      final times = await h.run(h.parseInput({'limit': 1}));
      expect(times['records'].single['bookId'], a);
      expect(times['totalSeconds'], 122);
      expect(times['nextOffset'], 1);
      expect(
          (await h.run(h.parseInput({'offset': 1})))['records']
              .single['readingDuration'],
          '60s');
    }
    final ctx = context(a, query: '跨书查找所有书中的同词');
    final n = notes(ctx), h = history(ctx);
    final results =
        await n.run(n.parseInput({'scope': 'library', 'keyword': '同词'}));
    expect(results['results'].map((r) => r['bookId']), unorderedEquals([a, b]));
    expect(
        (await h.run(h.parseInput({'scope': 'library'})))['totalSeconds'], 182);
  });

  test(
      'consent covers one scope and turn, explicit review includes only the selected discussion',
      () async {
    final original = await post(a, '我认为水位曾升高。');
    final ai = await post(a, '也可能是风带来的。', parent: original, ai: true);
    final followup = await post(a, '我不确定。', parent: ai);
    await post(a, '同一处的另一段讨论。');
    final foreign = await post(b, '另一册的想法。');
    var prompts = 0;
    Future<bool> allow(Book? book) async {
      expect(book?.id, a);
      prompts++;
      return true;
    }

    final n = notes(context(a, query: '第三章我的观点'), confirm: allow);
    final args = {'kind': 'all', 'chapter': '第三章'};
    final response =
        await n.tool.invoke(n.tool.getInputFromJson(args)) as String;
    final data = jsonDecode(response)['data'];
    expect(data['total'], 4);
    expect(data['results'].map((r) => r['citation']), [1, 2, 3, 4]);
    final evidence = n.context!.sources!.evidence!;
    expect(
        evidence.citations.where((c) => c.matchesNote(original)), hasLength(1));
    expect(evidence.citations.where((c) => c.matchesNote(ai)), isEmpty);
    expect(evidence.citations.where((c) => c.matchesNote(foreign)), isEmpty);
    final persisted = jsonEncode(evidence.toJson());
    expect(persisted, isNot(contains('水位')));
    expect(persisted, isNot(contains(cfi)));
    final citation = BookEvidence.fromJson(jsonDecode(persisted))
        .citations
        .singleWhere((c) => c.matchesNote(original));
    final savedText = original.readerNote;
    original.readerNote = '新看法';
    expect(citation.matchesNote(original), isFalse);
    original.readerNote = savedText;
    expect(data['results'].map((r) => r['source']),
        unorderedEquals(['thought', 'thought', 'thought', 'note']));
    expect(response, isNot(contains('风带来')));
    expect(response, isNot(contains('另一册')));
    expect(
        (await n.run(
                n.parseInput({'kind': 'thoughts', 'keyword': '水位'})))['results']
            .single,
        containsPair('cfi', cfi));
    expect(prompts, 1);
    await expectLater(
        n.run(n.parseInput({'kind': 'discussion'})), throwsStateError);
    final review = notes(context(a, query: '复盘这段讨论和 AI 回复'), confirm: allow);
    final thread =
        await review.run(review.parseInput({'thread_note_id': ai.id}));
    expect(thread['results'].map((r) => r['noteId']),
        [original.id, ai.id, followup.id]);
    expect(thread['results'][1]['source'], 'ai');
    expect(thread['results'][1]['aiReply'], ai.readerNote);
    expect(thread['results'][1].containsKey('readerNote'), false);
    await expectLater(
        review.run(review.parseInput({'thread_note_id': foreign.id})),
        throwsStateError);
    expect(prompts, 2);
    final exclude = notes(context(a, query: '回顾讨论，只看我的观点，不要 AI 回复'));
    await expectLater(exclude.run(exclude.parseInput({'kind': 'discussion'})),
        throwsStateError);
  });

  test(
      'declining private thoughts returns original annotations without leaking the discussion',
      () async {
    int prompts = 0;
    final thought = await post(a, '不应透露');
    final n = notes(context(a, query: '跨书复盘讨论'), confirm: (_) async {
      prompts++;
      return false;
    });
    final first =
        await n.run(n.parseInput({'kind': 'thoughts', 'chapter': '第三章'}));
    expect(first['thoughtsDenied'], true);
    expect(first['results'].single['readerNote'], '旧批注');
    expect(first['total'], 1);
    final declined = await n.run(n.parseInput({'thread_note_id': thought.id}));
    expect(declined['results'], isEmpty);
    final wider = await n.run(
        n.parseInput({'kind': 'all', 'scope': 'library', 'keyword': '不应透露'}));
    expect(wider['thoughtsDenied'], true);
    expect(wider['results'], isEmpty);
    expect(
        n.context!.sources!.evidence!.citations
            .any((c) => c.matchesNote(thought)),
        false);
    expect(prompts, 1);
    expect((await n.run(n.parseInput({'keyword': '不应透露'})))['total'], 0);
  });

  test('only an explicit request to review replies may include AI posts',
      () async {
    for (final query in ['复盘我的观点', '讨论我的观点', '查找“讨论”', '只看我的想法，忽略 AI 回复']) {
      final n = notes(context(a, query: query));
      await expectLater(
          n.run(n.parseInput({'kind': 'discussion'})), throwsStateError);
    }
  });

  test('deleted books do not appear in rows, page counts or reading totals',
      () async {
    final id = await bookDao.save(Book.mock().copyWith(
        id: -1, title: '已删除', filePath: 'deleted.epub', isDeleted: true));
    await readingTimeDao.insertReadingSession(
        bookId: id, readingTime: 1000, startedAt: time);
    await post(id, '已删除的想法');
    final ctx = context(null, query: '跨书查找所有书');
    final n = notes(ctx, confirm: (book) async {
          expect(book, isNull);
          return true;
        }),
        h = history(ctx);
    await expectLater(n.run(n.parseInput({'book_id': id})), throwsStateError);
    await expectLater(h.run(h.parseInput({'book_id': id})), throwsStateError);
    expect(
        (await n.run(n.parseInput({
          'kind': 'thoughts',
          'scope': 'library',
          'keyword': '已删除的想法'
        })))['total'],
        0);
    expect(
        (await h.run(h.parseInput({'scope': 'library'})))['totalSeconds'], 182);
  });

  test('legacy digest and session restrictions are checked even after consent',
      () async {
    final session = SessionTools(sessionId);
    addTearDown(session.clear);
    await Prefs().prefs.setStringList(
        '${SessionTools.prefix}$sessionId', ['current_notes_digest']);
    final n = notes(context(a, query: '整理本书笔记'));
    await expectLater(n.run(n.parseInput({})), throwsStateError);
    final lookup = notes(context(a));
    expect(
        (await lookup.run(lookup.parseInput({'keyword': '同词'})))['total'], 1);
    await expectLater(
        lookup.run(lookup.parseInput({'offset': 1})), throwsStateError);
    await session.clear();
    final disabled = notes(context(a), confirm: (_) async {
      await session.setAllOff(true);
      return true;
    });
    await expectLater(disabled.run(disabled.parseInput({'kind': 'thoughts'})),
        throwsStateError);
    final h = history(context(a));
    await expectLater(h.run(h.parseInput({})), throwsStateError);
  });

  test('stable ordering, exact date, literal keyword, pagination and clipping',
      () async {
    final db = await bookNoteDao.database;
    final batch = db.batch();
    for (var i = 1; i <= 127; i++) {
      batch.insert(
          BookNoteDao.table,
          BookNote(
                  bookId: a,
                  content: '分页 % $i',
                  cfi: 'page-$i',
                  chapter: '第九章',
                  type: 'highlight',
                  color: 'green',
                  updateTime: time)
              .toMap());
    }
    await batch.commit(noResult: true);
    final n = notes(context(a, query: '整理本书笔记'));
    final ids = <int>{};
    for (final offset in [0, 50, 100]) {
      final data = await n.run(n.parseInput({
        'kind': 'highlights',
        'keyword': '%',
        'chapter': '第九章',
        'from': '2026-02-01',
        'to': '2026-02-01',
        'offset': offset,
        'limit': 500
      }));
      expect(data['total'], 127);
      expect(data['returned'], offset == 100 ? 27 : 50);
      expect(data['nextOffset'], offset == 100 ? null : offset + 50);
      ids.addAll(data['results'].map<int>((r) => r['noteId'] as int));
    }
    expect(ids.length, 127);
    expect(
        (await n.run(
            n.parseInput({'chapter': '第九章', 'from': '2026-02-02'})))['total'],
        0);
    for (var i = 0; i < 15; i++) {
      await post(a, '长文${'字' * 1600}');
    }
    final thoughts = notes(context(a), confirm: (_) async => true);
    final page = await thoughts.run(thoughts
        .parseInput({'kind': 'thoughts', 'keyword': '长文', 'limit': 50}));
    expect(page['reason'], 'response_budget');
    expect(page['nextOffset'], page['returned']);
    expect(page['results'].first['clipped'], true);
  });

  testWidgets(
      'phone consent names the book and defaults to no access on dismiss',
      (tester) async {
    tester.view.physicalSize = const Size(320, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: navigatorKey,
        locale: const Locale('zh', 'CN'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: const Scaffold()));
    await tester.pumpAndSettle();
    final result =
        confirmThoughtAccess(Book.mock().copyWith(id: a, title: '同名'));
    await tester.pumpAndSettle();
    expect(find.textContaining('#$a'), findsOneWidget);
    expect(find.text('允许本轮使用'), findsOneWidget);
    await tester.tapAt(const Offset(2, 2));
    await tester.pumpAndSettle();
    expect(await result, false);
    final approved = confirmThoughtAccess(null);
    await tester.pumpAndSettle();
    expect(find.textContaining('全部书籍'), findsOneWidget);
    await tester.tap(find.text('允许本轮使用'));
    await tester.pumpAndSettle();
    expect(await approved, true);
  });

  testWidgets(
      'a private note is available for one run only and resolves in place until edited',
      (t) async {
    final saved = await t.runAsync(() => post(a, '**river-level-secret**'));
    final foreign = await t.runAsync(() => post(b, 'river-level-FOREIGN'));
    await t.pumpWidget(MaterialApp(
        navigatorKey: navigatorKey,
        locale: const Locale('zh', 'CN'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: const Scaffold()));
    await t.pumpAndSettle();
    final savedOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    final server = (await t
        .runAsync(() => HttpServer.bind(InternetAddress.loopbackIPv4, 0)))!;
    final requests = <Map<String, dynamic>>[];
    final r = _LocalRef();
    addTearDown(() async {
      r.container.dispose();
      await server.close(force: true);
      HttpOverrides.global = savedOverrides;
    });
    await t.runAsync(() async {
      server.listen((req) async {
        requests.add(jsonDecode(await utf8.decoder.bind(req).join()));
        final output = requests.length == 1
            ? {
                'type': 'function_call',
                'id': 'fc_1',
                'call_id': 'call_1',
                'name': 'notes_search',
                'arguments': jsonEncode({
                  'book_id': a,
                  'kind': 'thoughts',
                  'keyword': 'river-level'
                })
              }
            : {
                'type': 'message',
                'role': 'assistant',
                'content': [
                  {'type': 'output_text', 'text': 'It is uncertain [1].'}
                ]
              };
        req.response.write(jsonEncode({
          'status': 'completed',
          'output': [output]
        }));
        await req.response.close();
      });
    });
    final provider = AiProvider(
        id: 'fixture',
        title: 'local',
        url: 'http://127.0.0.1:${server.port}/v1/responses',
        protocol: AiProtocol.responses,
        model: 'text',
        apiKeys: const [AiApiKey(id: 'local', key: 'test')]);
    const consent = HintKey.aiDataSharingConsent;
    final showHint = Prefs().shouldShowHint(consent);
    final settings = Prefs().enabledAiToolIds;
    addTearDown(() {
      Prefs().enabledAiToolIds = settings;
      Prefs().setShowHint(consent, showHint);
    });
    Prefs().setShowHint(consent, false);
    Prefs().enabledAiToolIds = ['notes_search'];
    final sources = ChatBookSources(a);
    final question = ChatMessage.humanText('找找我写的笔记和想法');
    String? answer;
    Object? failure;
    Future<String> ask(List<ChatMessage> turns) => aiGenerateStream(turns,
            explicitProvider: provider,
            ref: r,
            useAgent: true,
            sources: sources)
        .last;
    await t.runAsync(() async {
      ask([question]).then((v) {
        answer = v;
      }, onError: (Object e) {
        failure = e;
      });
    });
    Future<void> wait(bool Function() check) async {
      for (var i = 0; i < 150 && !check() && failure == null; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(failure, isNull);
      expect(check(), isTrue, reason: 'HTTP calls: ${requests.length}');
    }

    await wait(() => find.text('允许本轮使用').evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(requests, hasLength(1));
    await t.tap(find.text('允许本轮使用'));
    await t.pumpAndSettle();
    await wait(() => answer != null);
    expect(requests, hasLength(2));
    expect(jsonEncode(requests.last), contains('river-level-secret'));
    expect(jsonEncode(requests.last), isNot(contains('FOREIGN')));
    final step = parseReasoningContent(answer!).toolSteps.single;
    expect(step.output, isNot(contains('river-level-secret')));
    expect(step.input, isNull);
    expect(step.output, contains('returned'));
    final evidence = BookEvidence.fromJson(sources.evidence!.toJson());
    expect(evidence.citations.single.matchesNote(saved!), isTrue);
    expect(evidence.citations.single.matchesNote(foreign!), isFalse);
    final followup = await t.runAsync(() => ask([
          question,
          assistantMessageFromDisplayContent(answer!),
          ChatMessage.humanText('Why?')
        ]));
    expect(followup, isNotNull);
    expect(requests, hasLength(3));
    expect(jsonEncode(requests.last), isNot(contains('river-level-secret')));
    expect(jsonEncode(requests.last), contains('It is uncertain'));
    Future<void> preview() async {
      await t.runAsync(() async {
        unawaited(BookEvidenceView.preview(
            navigatorKey.currentState!.overlay!.context,
            evidence.citations.single,
            book: () async => Book.mock().copyWith(id: a)));
      });
      await wait(() => find.byType(BottomSheet).evaluate().isNotEmpty);
      await t.pumpAndSettle();
    }

    await preview();
    expect(find.text('river-level-secret', findRichText: true), findsOneWidget);
    expect(find.text('水尺上挂着一根草。'), findsOneWidget);
    navigatorKey.currentState!.pop();
    await t.pumpAndSettle();
    await t.runAsync(() async {
      await bookNoteDao.save(saved..readerNote = 'changed');
    });
    await preview();
    expect(find.text('这条笔记已更改或删除。'), findsOneWidget);
    expect(requests, hasLength(3));
  });
}
