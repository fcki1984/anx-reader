import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/tag.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/chapter_content_bridge.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/langchain_registry.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/personal_memory_tool.dart';
import 'package:anx_reader/service/ai/tools/repository/tag_proposal.dart';
import 'package:anx_reader/service/ai/tools/tool_proposal.dart';
import 'package:anx_reader/service/ai/tools/tool_selection.dart';
import 'package:anx_reader/service/bookshelf/bookshelf_organize_service.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/create_book_note_step_tile.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/proposal_review.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/session_tool_dialog.dart';
import 'package:anx_reader/widgets/ai/tool_step_tile.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/tools.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Ref extends Fake implements WidgetRef {
  final container = ProviderContainer();
  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

Future<Map> invoke(Tool tool, Map<String, dynamic> args) async =>
    jsonDecode(await tool.invoke(tool.getInputFromJson(args)) as String);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Ref ref;
  late AiToolContext context;
  final chat = SessionTools('old');
  List<Tool> available() => AiToolRegistry.buildTools(context, chat.enabled);
  const c = 'current_chapter_content', h = 'chapter_content_by_href';
  const d = 'tags_list', t = 'books_tags_list';
  setUp(() async {
    SharedPreferences.setMockInitialValues({localSemanticKey: false});
    await Prefs().initPrefs();
    ref = _Ref();
    addTearDown(ref.container.dispose);
    context =
        AiToolContext(ref: ref, sources: ChatBookSources(1), sessionId: 'old');
  });

  test(
      'one chapter schema respects each grant, nested TOC, limits and a late revocation',
      () async {
    Prefs().enabledAiToolIds = [c, h];
    final reading = ref.read(currentReadingProvider.notifier);
    final book = Book.mock().copyWith(filePath: 'reading.epub');
    final reads = <String>[];
    reading.start(CurrentReadingState(book: book));
    ref.read(chapterContentBridgeProvider.notifier).state =
        ChapterContentHandlers(fetchCurrentChapter: ({maxCharacters}) async {
      reads.add('current');
      return 'active';
    }, fetchChapterByHref: (href, {maxCharacters}) async {
      reads.add(href);
      if (href == 'a') return '';
      return 'x' * 15000;
    });
    expect(available(), isEmpty);
    reading.update(chapterHref: 'a', chapterTitle: 'A');
    ref.read(bookTocProvider.notifier).setToc([
      TocItem.fromJson({
        'id': 'a',
        'label': 'A',
        'href': 'a',
        'subitems': [
          {'id': 'b', 'label': 'B', 'href': 'b#2'}
        ]
      })
    ]);
    final both = available().single;
    expect(both.name, 'read_chapter');
    for (final question in ['总结第三章', '概括这一章']) {
      expect(
          (await selectTurnTools([both], question, bookAttached: true))
              .single
              .name,
          both.name);
    }
    expect((await invoke(both, {}))['data']['content'], 'active');
    final result =
        (await invoke(both, {'href': 'b#2', 'maxCharacters': 700}))['data'];
    expect(result['content'], 'x' * 700);
    expect(result['bookId'], book.id);
    expect(result['title'], 'B');
    expect(result['href'], 'b#2');
    expect(
        (await invoke(both, {'href': 'b#2'}))['data']['content'].length, 12000);
    for (final bad in [null, '', 'gone', 'b', ' b#2', 1]) {
      expect((await invoke(both, {'href': bad}))['status'], 'error');
    }
    expect((await invoke(both, {'href': 'gone'}))['message'],
        contains('Missing chapter'));
    expect((await invoke(both, {'href': 'a'}))['message'],
        contains('No readable text'));
    await chat.setEnabled(h, false);
    expect((await invoke(both, {'href': 'b#2'}))['message'],
        contains('Permission revoked'));
    final current = available().single;
    expect(current.inputJsonSchema['properties'], isNot(contains('href')));
    await chat.followGlobal();
    Prefs().enabledAiToolIds = [h];
    final byHref = available().single;
    expect(byHref.inputJsonSchema['required'], ['href']);
    expect((await invoke(byHref, {}))['status'], 'error');
    expect((await invoke(current, {'href': 'b#2'}))['status'], 'error');
    reading.finish();
    expect((await invoke(byHref, {'href': 'b#2'}))['status'], 'error');
    expect(available(), isEmpty);
    expect(reads, ['current', 'b#2', 'b#2', 'a']);
  });

  test(
      'an authorized relative date accompanies a record lookup without a clock schema',
      () async {
    Prefs().enabledAiToolIds = ['current_time', 'reading_history'];
    const query = '这周读了多久？';
    final tools = await selectTurnTools(available(), query, bookAttached: true);
    expect(tools.map((e) => e.name), ['reading_history']);
    String system() =>
        LangchainAiRegistry(ref, sessionId: 'old', readerQuery: query)
            .buildAgentSystemMessageForTest(isReading: true)
            .contentAsString;
    expect(
        system(), contains(DateTime.now().toIso8601String().split('T').first));
    expect(turnLocalDate('> 这周读了多久？\n谈谈树', chat.enabled), isNull);
    expect(turnLocalDate('现在几点，这周读了多久？', chat.enabled), isNull);
    expect(
        turnLocalDate('查看昨天的笔记', ['current_time', 'notes_search']), isNotNull);
    await chat.setEnabled('current_time', false);
    expect(system(), isNot(contains('Local date for record filters')));
  });

  test(
      'tool receipts name the attached book, explain duration and separate cancellation from writing',
      () async {
    final l = await L10n.delegate.load(const Locale('en'));
    String? subtitle(String name, Map data) => toolResultSubtitle(
        ParsedToolStep(
            name: name,
            status: 'success',
            output: jsonEncode({'name': name, 'status': 'ok', 'data': data})),
        l);
    expect(subtitle('reading_history', {'totalSeconds': 120}),
        l.aiToolReadingHistoryDescription);
    expect(subtitle('personal_memory', {'applied': true}), l.toolApplied);
    expect(subtitle('chapter_rule', {'cancelled': true}), l.toolNotApplied);
    expect(subtitle('chapter_rule', {'matches': 2}), isNull);
    Prefs().enabledAiToolIds = ['current_reading_metadata'];
    ref.read(currentReadingProvider.notifier).start(
        CurrentReadingState(book: Book.mock().copyWith(title: 'Harbor')));
    final read = available().single;
    expect(
        subtitle(read.name, (await invoke(read, {}))['data']), 'Harbor (#1)');
    await chat.setEnabled('current_reading_metadata', false);
    expect((await invoke(read, {}))['status'], 'error');
  });

  group('local library', () {
    late Book a, b;
    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final root = await Directory.systemTemp.createTemp('anx_proposal_');
      addTearDown(() async {
        await DBHelper.close();
        testDocumentsPathOverride = null;
        testCacheDirOverride = null;
        await root.delete(recursive: true);
      });
      testDocumentsPathOverride = root.path;
      testCacheDirOverride = root;
      await Directory('${root.path}/databases').create();
      await initBasePath();
      await DBHelper().initDB();
      a = Book.mock().copyWith(id: -1, title: 'One', filePath: 'a.epub');
      b = Book.mock().copyWith(id: -1, title: 'Two', filePath: 'b.epub');
      a.id = await bookDao.save(a);
      b.id = await bookDao.save(b);
    });

    test(
        'dictionary, explicit books and discovery expose one scoped tool in an old chat',
        () async {
      Prefs().enabledAiToolIds = [d, t];
      final key = await tagDao.insertTag('Port');
      await bookTagDao.addRelation(bookId: a.id, tagId: key);
      final tags = available().single;
      expect(tags.name, 'query_tags');
      final found = await selectTurnTools([tags], 'hello');
      expect(found.single.name, 'discover_tools');
      expect((await invoke(found.single, {'query': '书籍标签'}))['data']['added'],
          ['query_tags']);
      expect(found.last, same(tags));
      final dictionary = (await invoke(tags, {}))['data'].single;
      expect(dictionary['name'], 'Port');
      expect(dictionary.containsKey('bookId'), false);
      final books = (await invoke(tags, {
        'bookIds': [b.id]
      }))['data'] as List;
      expect(books.single['bookTitle'], 'Two');
      expect(books.single['tags'], isEmpty);
      for (final filter in [
        null,
        [],
        [0],
        ['2'],
        [1, -1]
      ]) {
        expect((await invoke(tags, {'bookIds': filter}))['status'], 'error');
      }
      await chat.setEnabled(t, false);
      expect(available().single.inputJsonSchema['properties'], isEmpty);
      expect(
          (await invoke(tags, {
            'bookIds': [a.id]
          }))['status'],
          'error');
      Prefs().enabledAiToolIds = [t];
      expect(available(), isEmpty);
      await chat.followGlobal();
      final mapped = available().single;
      expect(mapped.inputJsonSchema['required'], ['bookIds']);
      expect((await invoke(mapped, {}))['status'], 'error');
      expect(
          (await invoke(mapped, {
            'bookIds': [a.id]
          }))['data']
              .single['tags']
              .single['name'],
          'Port');
    });

    Future<ToolProposal> propose(
        String name, Map<String, dynamic> input) async {
      final result =
          await invoke(available().firstWhere((e) => e.name == name), input);
      expect(result['status'], 'ok', reason: result.toString());
      return ToolProposal(name, result['data']['plan']);
    }

    test('a tag merge covers the source assignments as well as both names',
        () async {
      Prefs().enabledAiToolIds = ['apply_book_tags'];
      final old = await tagDao.insertTag('Port');
      final target = await tagDao.insertTag('Harbor');
      await bookTagDao.addRelation(bookId: a.id, tagId: old);
      await bookTagDao.addRelation(bookId: a.id, tagId: target);
      Future<ToolProposal> merge() => propose('apply_book_tags', {
            'updateTags': [
              {'id': old, 'name': 'Harbor'}
            ]
          });
      final stale = await merge();
      await bookTagDao.addRelation(bookId: b.id, tagId: old);
      await expectLater(applyTagProposal(stale), throwsStateError);
      expect(await tagDao.getTagById(old), isNotNull);
      final fresh = await merge();
      expect((await fresh.review('old')).targets.join(), contains('Port'));
      await applyTagProposal(fresh);
      expect(await tagDao.getTagById(old), isNull);
      for (final book in [a, b]) {
        expect(await bookTagDao.fetchTagIdsForBook(book.id), [target]);
      }
    });

    test(
        'an old note card requires local review, another edit invalidates review and no session can reuse it',
        () async {
      final draft = <String, dynamic>{
        'bookId': a.id,
        'bookTitle': a.title,
        'chapter': 'Chapter 1',
        'cfi': 'cfi',
        'readerNote': 'personal',
        'excerpt': 'shore',
      };
      final legacy = ToolProposal('create_book_note', draft);
      final l = await L10n.delegate.load(const Locale('en'));
      expect(proposalStatus(l, legacy, 'old'), l.toolReviewHere);
      expect(await saveConfirmedBookNote(draft), isFalse);
      final review = await legacy.review('old');
      expect(review.targets.join(), contains('One'));
      await bookDao.updateBook(a.copyWith(title: 'Changed'));
      await expectLater(legacy.confirmReview('old', review), throwsStateError);
      await bookDao.updateBook(a);
      await legacy.confirmReview('old', await legacy.review('old'));
      expect(proposalStatus(l, legacy, 'old'), l.toolPending);
      expect(proposalStatus(l, legacy, 'another'), l.toolStale);
      expect(await saveConfirmedBookNote(draft), isTrue);
      expect(proposalStatus(l, ToolProposal('create_book_note', draft), 'old'),
          l.toolApplied);
      expect(await saveConfirmedBookNote(draft), isFalse);
    });

    testWidgets(
        'a cached note shows review, proposal and committed states on a phone',
        (tester) async {
      final draft = <String, dynamic>{
        'bookId': a.id,
        'bookTitle': a.title,
        'chapter': 'Pier',
        'cfi': 'cfi',
        'readerNote': 'personal',
        'excerpt': 'shore',
      };
      final legacy = ToolProposal('create_book_note', draft);
      await tester.binding.setSurfaceSize(const Size(360, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      Future<L10n> render() async {
        await tester.pumpWidget(MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(
              body: ListView(children: [
            CreateBookNoteStepTile(
              key: UniqueKey(),
              sessionId: 'old',
              step: ParsedToolStep(
                name: 'create_book_note',
                status: 'success',
                output: jsonEncode({
                  'name': 'create_book_note',
                  'status': 'ok',
                  'data': {'requiresConfirmation': true, 'draft': draft}
                }),
              ),
            )
          ])),
        ));
        await tester.pumpAndSettle();
        return L10n.of(tester.element(find.byType(Scaffold)));
      }

      final l = await render();
      expect(find.text(l.toolReviewHere), findsOneWidget);
      expect(find.text(l.toolRecheck), findsOneWidget);
      FilledButton saveButton() =>
          tester.widget(find.byWidgetPredicate((w) => w is FilledButton));
      expect(saveButton().onPressed, isNull);
      await tester.runAsync(() async {
        await legacy.confirmReview('old', await legacy.review('old'));
      });
      await render();
      expect(find.text(l.toolPending), findsOneWidget);
      expect(saveButton().onPressed, isNotNull);
      expect(await tester.runAsync(() => saveConfirmedBookNote(draft)), isTrue);
      await render();
      expect(find.text(l.toolApplied), findsOneWidget);
      expect(saveButton().onPressed, isNull);
    });

    test(
        'stale tag, group and session changes block writes, applied receipts survive rebuilding',
        () async {
      Prefs().enabledAiToolIds = ['apply_book_tags', 'bookshelf_organize'];
      Future<ToolProposal> tags() => propose('apply_book_tags', {
            'books': [
              {
                'bookId': a.id,
                'bookTitle': a.title,
                'tags': ['port']
              }
            ],
            'createTags': [
              {'name': 'port', 'rgb': '0x3344aa'}
            ],
          });
      final stale = await tags();
      expect(stale.pending, isTrue);
      expect(await tagDao.fetchAllTags(), isEmpty);
      final other = await tagDao.insertTag('Other');
      await bookTagDao.addRelation(bookId: a.id, tagId: other);
      await expectLater(applyTagProposal(stale), throwsStateError);
      expect(await tagDao.getTagByName('port'), isNull);
      final fresh = await tags();
      await chat.setAllOff(true);
      await expectLater(applyTagProposal(fresh), throwsStateError);
      await chat.setAllOff(false);
      await applyTagProposal(fresh);
      expect((await bookTagDao.fetchTagsForBook(a.id)).single.name, 'port');
      expect(ToolProposal(fresh.name, fresh.plan).applied, isTrue);
      await expectLater(applyTagProposal(fresh), throwsStateError);

      Future<ToolProposal> group() => propose('bookshelf_organize', {
            'groups': [
              {
                'groupId': a.id,
                'name': 'Harbor',
                'createNew': true,
                'bookIds': [a.id, b.id]
              }
            ]
          });
      final moving = await group();
      await bookDao.updateBook(b.copyWith(groupId: 899));
      await expectLater(applyBookshelfProposal(moving), throwsStateError);
      expect((await bookDao.selectBookById(a.id)).groupId, 0);
      expect(
          (await (await bookDao.database).query('tb_groups', where: 'id > 0')),
          isEmpty);
      final preview = await group();
      await applyBookshelfProposal(preview);
      expect((await bookDao.selectBookById(b.id)).groupId, a.id);
      expect(preview.applied, isTrue);
      final notEmpty = await propose('bookshelf_organize', {
        'groups': [],
        'ungroupedBookIds': [a.id],
        'cleanupGroupIds': [a.id]
      });
      // The first update has already run by the time the still-occupied
      // folder is detected. SQLite must roll back the move as well.
      await expectLater(applyBookshelfProposal(notEmpty), throwsStateError);
      expect((await bookDao.selectBookById(a.id)).groupId, a.id);
      expect(
          (await Prefs().buildPrefsBackupMap())
              .keys
              .where((k) => k.startsWith('localChatTools.')),
          isEmpty);
    });
  });

  Future<BuildContext> open(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const MaterialApp(
        locale: Locale('en'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold()));
    await tester.pumpAndSettle();
    return tester.element(find.byType(Scaffold));
  }

  testWidgets(
      'the app shows scope, draft selection, blockers and reset differences locally',
      (tester) async {
    final host = await open(tester);
    final l = L10n.of(host);
    Prefs().enabledAiToolIds = [
      'calculator',
      'current_time',
      'current_reading_metadata'
    ];
    await chat.setEnabled('current_time', false);
    final dialog = showSessionToolDialog(host, ref,
        sessionId: 'old',
        bookId: null,
        query: '2 + 5',
        turnSelection: (skillIds: {}, memoryIds: null, sources: {}));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining(l.toolNoBook), findsWidgets);
    expect(find.textContaining(l.toolDisabledGlobally), findsWidgets);
    expect(find.textContaining(l.toolMatched), findsOneWidget);
    expect(find.text(l.aiTurnExcluded), findsOneWidget);
    expect(chat.skillIds, isNull);
    expect(find.textContaining(l.toolDisabledHere), findsWidgets);
    Navigator.pop(host);
    await tester.pumpAndSettle();
    await dialog;
    final book = Book.mock().copyWith(title: 'Harbor');
    ref
        .read(currentReadingProvider.notifier)
        .start(CurrentReadingState(book: book));
    final bound = showSessionToolDialog(host, ref,
        sessionId: 'old', bookId: book.id, memoryBook: book, query: '2 + 5');
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('Harbor (#1)'), findsOneWidget);
    expect(find.textContaining(l.toolNotMatched), findsWidgets);
    Navigator.pop(host);
    await tester.pumpAndSettle();
    await bound;
    final reset = confirmToolReset(host);
    await tester.pumpAndSettle();
    expect(find.textContaining(l.aiToolBooksTagsListName), findsOneWidget);
    expect(find.textContaining(l.aiToolCalculatorName), findsNothing);
    await tester.tap(find.text(l.commonCancel));
    await tester.pumpAndSettle();
    expect(await reset, isFalse);
    expect(Prefs().enabledAiToolIds, hasLength(3));
  });

  testWidgets(
      'memory confirmation shows original texts across nested merges and rejects stale edits',
      (tester) async {
    final host = await open(tester);
    final l = L10n.of(host);
    const a = PersonalMemory('1', 'Original A', [], true, null);
    const b = PersonalMemory('2', 'Original B', [], true, null);
    const c = PersonalMemory('3', 'Original C', [], true, null);
    for (final memory in [a, b, c]) {
      await memory.save();
    }
    final merged = await PersonalMemory.merge([a, b], 'A+B');
    final tool = PersonalMemoryTool(() => host);
    final result = expectLater(
        tool.run({
          'action': 'merge',
          'ids': [merged.id, c.id],
          'text': 'All'
        }),
        throwsStateError);
    await tester.pumpAndSettle();
    for (final line in [
      l.toolMemoryScope,
      'A+B',
      'Original A',
      'Original B',
      'Original C',
      'All'
    ]) {
      expect(find.text(line), findsOneWidget);
    }
    await c.copyWith(text: 'Changed').save();
    await tester.tap(find.widgetWithText(FilledButton, l.aiMemoryMerge));
    await tester.pumpAndSettle();
    await result;
    expect(PersonalMemory.all(), hasLength(2));
  });
}
