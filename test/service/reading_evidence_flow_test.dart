import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/visualization_tool.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/visualization_step_tile.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:anx_reader/widgets/ai/interactive_reply.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

typedef _Json = Map<String, dynamic>;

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

/// Only model decisions and wording are scripted. This endpoint has no book,
/// index or expected passages. It can only read the Responses request. This
/// exercises the tool/answer/preview contract, not model or ranking quality.
class _ReadingModel {
  final requests = <_Json>[];
  final children = <_Json>[];
  Object? failure;

  Future<void> handle(HttpRequest request) async {
    try {
      if (request.method != 'POST' || request.uri.path != '/v1/responses') {
        throw StateError('Unexpected endpoint: ${request.uri.path}');
      }
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as _Json;
      if (body['model'] == 'child') {
        children.add(body);
      } else {
        requests.add(body);
      }
      request.response.write(jsonEncode({
        'status': 'completed',
        'output': [_reply(body)],
      }));
    } catch (error, stack) {
      failure = '$error\n$stack';
      request.response.statusCode = 400;
    } finally {
      await request.response.close();
    }
  }

  _Json _reply(_Json body) {
    final input = (body['input'] as List).cast<_Json>();
    final question =
        input.lastWhere((e) => e['role'] == 'user')['content'] as String;
    final results = <_Json>[];
    for (final item
        in input.where((e) => e['type'] == 'function_call_output')) {
      final call = input.singleWhere((e) =>
          e['type'] == 'function_call' && e['call_id'] == item['call_id']);
      final result = jsonDecode(item['output'] as String) as _Json;
      if (result['status'] != 'ok' || result['name'] != call['name']) {
        throw StateError('Failed or mismatched tool result: $result');
      }
      results.add(result['data'] as _Json);
    }

    _Json call(String name, _Json args) {
      final schema =
          (body['tools'] as List).singleWhere((e) => e['name'] == name);
      final fields = schema['parameters']['properties'] as Map;
      if (!args.keys.every(fields.containsKey)) {
        throw StateError('Unknown arguments');
      }
      return {
        'type': 'function_call',
        'id': 'fc_${requests.length}',
        'call_id': 'call_${requests.length}',
        'name': schema['name'],
        'arguments': jsonEncode(args),
      };
    }

    _Json answer(String text) => {
          'type': 'message',
          'role': 'assistant',
          'content': [
            {'type': 'output_text', 'text': text}
          ],
        };

    if (body['model'] == 'child') {
      final task = jsonDecode(question);
      final texts = (task['candidates'] as List).cast<_Json>();
      final query = task['task'] as String;
      final hits =
          texts.where((c) => (c['text'] as String).contains(query)).toList();
      final selected = [
        if (hits.isNotEmpty) hits.first['id'],
        if (query == '林舟' && hits.isNotEmpty)
          for (final c in texts)
            if ((c['text'] as String).contains('没有')) c['id']
      ];
      return answer(jsonEncode({'select': selected}));
    }
    if (question == '这两个人我总分不清。') {
      if (results.isEmpty) {
        return call(VisualizationTool.id, {
          'title': '库房里有两个同音的名字',
          'text': '林舟还笔，林洲写下日期。',
          'html': '<details><summary>林舟</summary>把笔还给了管理员</details>'
              '<details><summary>林洲</summary>写下日期</details>',
        });
      }
      if (results.single['accepted'] != true) throw StateError('Not accepted');
      return answer('林洲写下了日期，林舟把笔还给了管理员。');
    }
    if (question == '第二章叫什么？') return answer('回执。');
    if (question == '现在再给我画出来。') return answer('只用文字回答。');
    final match = RegExp(r'^(.+?)真的(.+?)了').firstMatch(question)!;
    final person = match[1]!;
    final action = match[2]!;
    const search = 'book_content_search';
    if (results.isEmpty) {
      return call(search, {'keyword': action});
    }
    String excerpt(_Json hit) => hit['matches'].single['match'] as String;
    final hits = (results.first['results'] as List).cast<_Json>();
    final direct =
        hits.where((hit) => excerpt(hit).contains(person)).firstOrNull;
    if (direct != null) {
      return answer('${excerpt(direct)} [${direct['source']}]');
    }
    if (results.length == 1) {
      return call(search, {'keyword': person});
    }
    final lookup = results[1];
    final names = (lookup['results'] as List).cast<_Json>();
    final index = names.indexWhere((hit) => excerpt(hit).contains(person));
    if (index < 0) return answer('找不到$person的记录，资料不足以确认。');
    final subject = names[index];
    final adjacent = names.singleWhere((hit) => excerpt(hit).contains('没有'));
    final statement = excerpt(adjacent).split('\n').last;
    if (!statement.contains('没有')) {
      throw StateError('Missing negative evidence');
    }
    if (question.contains('想法') && results.length == 2) {
      return call('notes_search', {'kind': 'thoughts', 'keyword': person});
    }
    final note = results[2]['results'].single;
    if (note['source'] != 'thought' || !note['readerNote'].contains(action)) {
      throw StateError('No matching reader thought');
    }
    final opinion = (note['readerNote'] as String).split('，').first;
    return answer('你写的是“$opinion” [${note['citation']}]。'
        '原文是“${excerpt(subject)}” [${subject['source']}]。$statement [${adjacent['source']}][99]\n'
        '```compare\n- 回执 [${adjacent['source']}]\n- 我的想法 [${note['citation']}]\n- 推测\n```');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book book;
  const nearName = '林洲签收了那批药，在清单上写下日期。';
  const subject = '林舟被叫到了库房门口。';
  const denial = '他没有在回执上落款，把笔还给了管理员。';
  const adjacent = '落款\n$denial';
  const thought = '林舟已签收，或许那支笔就是证据。';
  const foreign = '林舟签收了异地的货物。';
  const position = 'epubcfi(/6/2!/4/2/1:3)';

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('reading-evidence-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    book = Book.mock().copyWith(
        id: -1,
        title: '旧库房',
        filePath: 'store.epub',
        lastReadPosition: position,
        readingPercentage: .31);
    final epub = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf':
          '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="nav" href="toc.xhtml" properties="nav"/></manifest><spine><itemref idref="a"/></spine></package>',
      'toc.xhtml': '<html><body><nav><a href="a.xhtml#list">第一章 清单</a>'
          '<a href="a.xhtml#receipt">第二章 回执</a></nav></body></html>',
      // A subheading starts another indexed excerpt within the same chapter.
      'a.xhtml':
          '<html><head><title>旧库房</title></head><body><p id="list">$nearName</p>'
              '<p id="receipt">$subject</p><h2>落款</h2><p>$denial</p></body></html>',
    }.entries) {
      epub.addFile(ArchiveFile.string(item.key, item.value));
    }
    await File(book.fileFullPath).writeAsBytes(ZipEncoder().encode(epub));
    book.id = await bookDao.save(book);
    final edition = book.copyWith(id: -1, filePath: 'other.epub');
    epub.addFile(ArchiveFile.string('edition.txt', '另一个版本'));
    await File(edition.fileFullPath).writeAsBytes(ZipEncoder().encode(epub));
    final other = await bookDao.save(edition);
    for (final entry in {book.id: thought, other: foreign}.entries) {
      await bookNoteDao.addThought(
          bookId: entry.key,
          chapter: '第二章 回执',
          cfi: position,
          content: '库房门口',
          text: entry.value);
    }
  });
  tearDownAll(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  testWidgets(
      'a book chat retries a near name, cites the adjacent denial and the approved thought, and abstains for an unknown person',
      (tester) async {
    final model = _ReadingModel();
    final server = (await tester.runAsync(() async {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      s.listen(model.handle);
      return s;
    }))!;
    final previous = HttpOverrides.current;
    HttpOverrides.global = _LoopbackOnly(server.port);
    addTearDown(() async {
      HttpOverrides.global = previous;
      await server.close(force: true);
    });
    final service = AiProvider(
        id: 'fixture',
        title: 'Offline',
        protocol: AiProtocol.responses,
        model: 'text',
        models: ['child'],
        url: 'http://127.0.0.1:${server.port}/v1/responses',
        apiKeys: const [AiApiKey(id: 'fixture', key: 'local')]);
    await SearchAgent.book
        .select(AiRoute(providerId: service.id, model: 'child'));
    addTearDown(SearchAgent.delegates.dispose);
    Prefs()
      ..saveAiProviders([service])
      ..selectedAiService = service.id
      ..autoChatTitles = false
      ..aiShowFollowUpSuggestions = false
      ..enabledAiToolIds = ['book_content_search', 'notes_search']
      ..setShowHint(HintKey.aiDataSharingConsent, false);

    Future<void> waitFor(bool Function() ready) async {
      for (var i = 0; i < 500 && !ready() && model.failure == null; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(model.failure, isNull);
      expect(ready(), isTrue,
          reason:
              'Responses requests: ${model.requests.length}, visible: ${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data)}');
    }

    final opened = <BookPassage>[];
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh', 'CN'),
      home: AiChatStream(
          bookId: book.id,
          bookTitle: book.title,
          readerBook: book,
          onOpenPassage: opened.add),
    )));
    Future<void> send(String question) async {
      await waitFor(() => find.byIcon(Icons.send).evaluate().isNotEmpty);
      await tester.enterText(find.byType(TextField), question);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
    }

    const question = '林舟真的签收了那批药吗？请核对本书原文和我写的想法。';
    await send(question);
    final allow = find.text('允许本轮使用');
    await waitFor(() => allow.evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('#${book.id}'), findsOneWidget);
    expect(model.requests, hasLength(3));
    expect(model.children, hasLength(2));
    expect(model.children.every((r) => r['tools'] == null), isTrue);
    expect(jsonEncode(model.children), isNot(contains(thought)));
    expect(model.requests.first['instructions'], contains('bookId ${book.id}'));
    expect(jsonEncode(model.requests.first['input']), contains(question));
    for (final hidden in [nearName, subject, denial, thought]) {
      expect(jsonEncode(model.requests.first), isNot(contains(hidden)));
    }
    expect(jsonEncode(model.requests[1]), contains(nearName));
    expect(jsonEncode(model.requests[1]), isNot(contains(subject)));
    expect(jsonEncode(model.requests[1]), isNot(contains(denial)));
    expect(jsonEncode(model.requests[2]), contains(subject));
    expect(jsonEncode(model.requests[2]), contains(denial));
    expect(jsonEncode(model.requests), isNot(contains(thought)));
    await tester.tap(allow);
    await waitFor(() => find.byType(BookEvidenceView).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(model.requests, hasLength(4));
    expect(jsonEncode(model.requests.last), contains(thought));
    expect(jsonEncode(model.requests), isNot(contains(foreign)));
    final saved = (await tester.runAsync(AiHistoryStore.readHistory))!.single;
    expect(saved.completed, isTrue);
    expect(saved.bookId, book.id);
    expect(saved.toJson().toString(), isNot(contains(thought)));
    final answer = ChatCitation.answer(saved.messages.last as AIChatMessage);
    const prose = '你写的是“林舟已签收” [4]。原文是“$subject” [2]。$denial [3][99]';
    expect(answer, '$prose\n```compare\n- 回执 [3]\n- 我的想法 [4]\n- 推测\n```');
    expect(find.text('[99] 来源已失效'), findsOneWidget);
    expect(answer, isNot(contains('[1]')));
    Finder rendered(String text) => find
        .byWidgetPredicate((w) => w is StyledMarkdown && w.data.trim() == text);
    expect(rendered(prose), findsOneWidget);
    expect(find.text('未注明来源'), findsOneWidget);
    final evidence = saved.evidence[1]!;
    expect(evidence.citations.map((c) => c.number), [1, 2, 3, 4]);
    expect(evidence.citations.last.isNote, isTrue);
    expect(find.text('回答中引用的来源'), findsOneWidget);
    final consultedOnly = find.textContaining('[1] 第一章');
    expect(consultedOnly, findsNothing);
    final more = find.text('查看全部 4 处来源');
    await tester.ensureVisible(more);
    await tester.pumpAndSettle();
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(consultedOnly, findsOneWidget);
    navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    for (final (index, text) in [nearName, subject, adjacent].indexed) {
      final c = evidence.citations[index];
      final p = await tester.runAsync(
          () => BookIndex.instance.resolve(book, c.locator, c.digest));
      expect(c.quote(p!), text);
    }
    // The comparison and the source list open the same native preview.
    for (final (number, inComparison) in [
      (2, false),
      (3, false),
      (4, false),
      (3, true),
      (4, true)
    ]) {
      final target = inComparison
          ? find.descendant(
              of: find.byType(InteractiveReply),
              matching: find.text('[$number]'))
          : find.descendant(
              of: find.byType(BookEvidenceView),
              matching: find.textContaining('[$number] '));
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      final sheet = find.byType(BottomSheet);
      final preview =
          find.descendant(of: sheet, matching: find.byType(SelectableText));
      await waitFor(() => preview.evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      final title = number == 4 ? '[4] 旧库房 · 第二章 回执' : '第二章 回执';
      expect(find.descendant(of: sheet, matching: find.text(title)),
          findsOneWidget);
      if (number == 4) {
        expect(
            find.descendant(
                of: sheet, matching: find.text(thought, findRichText: true)),
            findsOneWidget);
      } else {
        final rich = tester.widget<SelectableText>(preview).textSpan!;
        final highlight = rich.children!
            .whereType<TextSpan>()
            .singleWhere((s) => s.style?.backgroundColor != null);
        expect(highlight.text, number == 2 ? subject : adjacent);
      }
      navigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      final unchanged =
          await tester.runAsync(() => bookDao.selectBookById(book.id));
      expect(unchanged!.lastReadPosition, position);
      expect(unchanged.readingPercentage, .31);
    }

    await tester.tap(find.byIcon(Icons.edit_document));
    await tester.pumpAndSettle();
    await send('岑照真的签收了那批药吗？请查本书原文。');
    await waitFor(() =>
        model.requests.length >= 7 &&
        find.byIcon(Icons.send).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    final records = (await tester.runAsync(AiHistoryStore.readHistory))!;
    final missing = records.singleWhere((e) => e.id != saved.id);
    const insufficient = '找不到岑照的记录，资料不足以确认。';
    expect(ChatCitation.answer(missing.messages.last as AIChatMessage),
        insufficient);
    expect(rendered(insufficient), findsOneWidget);
    final finalInput = (model.requests.last['input'] as List).cast<_Json>();
    final lastOutput =
        finalInput.lastWhere((item) => item['type'] == 'function_call_output');
    final emptySearch = jsonDecode(lastOutput['output'] as String)['data'];
    expect(emptySearch['keyword'], '岑照');
    expect(emptySearch['modes'], ['lexical']);
    expect(emptySearch['outcome'], 'empty');
    expect(emptySearch['reusedClues'], isTrue);
    expect(emptySearch['results'], isEmpty);
    expect(
        jsonEncode(model.requests.skip(4).toList()), isNot(contains(thought)));
    expect(model.requests, hasLength(7));

    // The local model can see the same schema with or without a diagram
    // keyword. Only an actual, accepted tool call results in a view.
    Prefs().enabledAiToolIds = ['book_content_search', VisualizationTool.id];
    await tester.tap(find.byIcon(Icons.edit_document));
    await tester.pumpAndSettle();
    await send('这两个人我总分不清。');
    await waitFor(() =>
        model.requests.length >= 9 &&
        find.byIcon(Icons.send).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(find.byType(VisualizationStepTile), findsOneWidget);
    expect(find.text('打开演示'), findsOneWidget);
    expect(find.byType(VisualizationPage), findsNothing);
    const explanation = '林洲写下了日期，林舟把笔还给了管理员。';
    expect(rendered(explanation), findsOneWidget);
    final textButton = find.text('查看文字');
    await tester.ensureVisible(textButton);
    await tester.pumpAndSettle();
    await tester.tap(textButton);
    await tester.pumpAndSettle();
    expect(find.byType(VisualizationPage), findsOneWidget);
    expect(find.text('林舟还笔，林洲写下日期。'), findsOneWidget);
    expect(find.textContaining('<details>'), findsNothing);
    navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    final calls = (model.requests[7]['tools'] as List).map((t) => t['name']);
    expect(calls, contains(VisualizationTool.id));
    expect(jsonEncode(model.requests[8]), isNot(contains('<details>')));
    expect(jsonEncode(model.requests[8]), isNot(contains('林舟还笔，林洲写下日期。')));
    final views = (await tester.runAsync(AiHistoryStore.readHistory))!;
    final entry =
        views.singleWhere((e) => e.id != saved.id && e.id != missing.id);
    final restart = (entry.messages.last as AIChatMessage).content;
    final step = parseReasoningContent(restart).toolSteps.single;
    expect(step.name, VisualizationTool.id);
    expect(step.status, 'success');
    expect(step.input, contains('<details>'));
    expect(reasoningContentToPlainText(restart), isNot(contains('<details>')));
    await send('第二章叫什么？');
    await waitFor(() =>
        model.requests.length >= 10 &&
        find.byIcon(Icons.send).evaluate().isNotEmpty);
    expect(jsonEncode(model.requests.last), isNot(contains('<details>')));
    expect(jsonEncode(model.requests.last), contains(VisualizationTool.id));
    expect(model.requests, hasLength(10));
    await SessionTools(entry.id).setEnabled(VisualizationTool.id, false);
    await send('现在再给我画出来。');
    await waitFor(() =>
        model.requests.length >= 11 &&
        find.byIcon(Icons.send).evaluate().isNotEmpty);
    expect(
        jsonEncode(model.requests.last), isNot(contains(VisualizationTool.id)));
    expect(model.requests, hasLength(11));
    expect(Prefs().enabledAiToolIds, contains(VisualizationTool.id));

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
