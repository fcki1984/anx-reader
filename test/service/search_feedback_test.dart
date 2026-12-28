import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_failure.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/search/delegated_search_tool.dart';
import 'package:anx_reader/service/ai/search/search_report.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/ai/tools/input/book_content_search_input.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/chat_web_permission_hint.dart';
import 'package:anx_reader/widgets/ai/tool_call_group.dart';
import 'package:anx_reader/widgets/ai/session_tool_dialog.dart';
import 'package:anx_reader/widgets/ai/tool_step_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain/langchain.dart';
import 'package:langchain_openai/langchain_openai.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _search = 'book_content_search';
const _route = AiRoute(providerId: 'offline', model: 'child');
const _service = AiProvider(
    id: 'offline',
    title: 'Offline',
    url: 'https://example.invalid',
    protocol: AiProtocol.responses,
    model: 'main',
    models: ['child'],
    apiKeys: [AiApiKey(id: 'test', key: 'secret-key')]);

class _Ref extends Fake implements WidgetRef {}

Widget _app(Widget body) => ProviderScope(
    child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(body: SingleChildScrollView(child: body))));

class _Parent extends BaseChatModel<ChatOpenAIOptions> {
  _Parent() : super(defaultOptions: const ChatOpenAIOptions());
  final prompts = <List<ChatMessage>>[];
  @override
  String get modelType => 'offline';
  @override
  void close() {}
  @override
  Future<ChatResult> invoke(PromptValue input, {ChatOpenAIOptions? options}) =>
      stream(input, options: options).last;
  @override
  Future<List<int>> tokenize(PromptValue input,
          {ChatOpenAIOptions? options}) async =>
      [];
  @override
  Stream<ChatResult> stream(PromptValue input, {ChatOpenAIOptions? options}) {
    prompts.add(input.toChatMessages());
    return Stream.value(prompts.length == 1
        ? const ChatResult(
            id: 'first',
            output: AIChatMessage(content: '', toolCalls: [
              AIChatMessageToolCall(
                  id: 'lookup',
                  name: _search,
                  argumentsRaw: '{"keyword":"harbor"}',
                  arguments: {'keyword': 'harbor'})
            ]),
            finishReason: FinishReason.toolCalls,
            metadata: {},
            usage: LanguageModelUsage())
        : const ChatResult(
            id: 'last',
            output: AIChatMessage(content: 'Unverified.'),
            finishReason: FinishReason.stop,
            metadata: {},
            usage: LanguageModelUsage()));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs()
      ..enabledAiToolIds = [_search]
      ..saveAiProviders([_service]);
    addTearDown(SearchAgent.delegates.dispose);
  });

  test(
      'ordinary chat never inherits the main model for book search, while thoughts stay scoped',
      () async {
    AiToolContext context({bool discussion = false, int? book = 9}) =>
        AiToolContext(
            ref: _Ref(),
            sessionId: 'one',
            sources: ChatBookSources(book),
            discussion: discussion);
    List<Tool> tools(AiToolContext c) =>
        AiToolRegistry.buildTools(c, [_search], allowWeb: true);
    expect(tools(context()), isEmpty);
    expect(tools(context(discussion: true, book: null)), isEmpty);
    await const TavilySettings(enabled: true, url: 'https://example.invalid')
        .save();
    await SearchAgent.web.select(_route);
    await SessionTools('one').setWeb(true);
    final direct = tools(context(discussion: true)).single;
    expect(direct.name, _search);
    final wrongId = direct.getInputFromJson({'bookId': 7, 'keyword': 'harbor'});
    final rejected = jsonDecode(await direct.invoke(wrongId) as String);
    expect(rejected['status'], 'error');
    expect(rejected.toString(), isNot(contains('harbor')));
    final input = direct.getInputFromJson({'keyword': 'harbor'});
    expect((input as BookContentSearchInput).bookId, 9);
    await SessionTools('one').setEnabled(_search, false);
    expect(jsonDecode(await direct.invoke(input) as String)['reason'],
        'permission');
    expect(tools(context(discussion: true)), isEmpty);
    await SessionTools('one').setEnabled(_search, true);
    await SessionTools('one').setWeb(false);
    await SearchAgent.book.select(_route);
    final delegated = tools(context()).single;
    expect(delegated.inputJsonSchema['properties'], isNot(contains('mode')));
    expect(delegated.inputJsonSchema['properties'], isNot(contains('bookId')));
    final other = tools(context(book: null)).single;
    expect(other.inputJsonSchema['required'], contains('bookId'));
    expect(
        jsonDecode(
            await other.invoke({'keyword': 'harbor'}) as String)['reason'],
        'book');
    await SearchAgent.book.select(null);
    expect(
        jsonDecode(
            await delegated.invoke({'keyword': 'harbor'}) as String)['reason'],
        'model');
    expect(tools(context()), isEmpty);
  });

  test('search errors reach the parent and saved step as a safe category',
      () async {
    await SearchAgent.book.select(_route);
    final search = DelegatedSearchTool(
        AiToolContext(
            ref: _Ref(), sessionId: 'one', sources: ChatBookSources(null)),
        SearchAgent.book);
    for (final (error, expected) in [
      (TimeoutException('secret-key'), SearchIssue.timeout),
      (AiFailure.timeout, SearchIssue.timeout),
      (StateError('private endpoint'), SearchIssue.failed),
    ]) {
      final result = search.serializeError(error);
      expect(result['reason'], expected.name);
      expect(jsonEncode(result), isNot(contains('secret-key')));
      expect(jsonEncode(result), isNot(contains('private endpoint')));
    }
    for (final issue in [
      SearchIssue.book,
      SearchIssue.permission,
      SearchIssue.model
    ]) {
      if (issue == SearchIssue.permission) {
        await SessionTools('one').setAllOff(true);
      }
      if (issue == SearchIssue.model) {
        await SessionTools('one').setAllOff(false);
        await SearchAgent.book.select(null);
      }
      final model = _Parent();
      final response = await CancelableLangchainRunner()
          .streamAgent(
              model: model,
              tools: [search.tool],
              history: [],
              input: 'Check the book')
          .last;
      final step = parseReasoningContent(response).toolSteps.single;
      expect(step.status, 'failed');
      expect(step.error, issue.name);
      expect(step.output, isNull);
      final observation = model.prompts.last.last.contentAsString;
      expect(observation, contains(issue.description));
      expect(observation, contains('Do not retry or switch tools.'));
      expect(observation, isNot(contains('secret-key')));
    }
  });

  testWidgets('a book delegate can be configured at the chat tool entry',
      (t) async {
    await t.pumpWidget(_app(Consumer(
        builder: (context, ref, _) => TextButton(
              onPressed: () => showSessionToolDialog(context, ref,
                  sessionId: 'one', bookId: null, query: ''),
              child: const Text('Tools'),
            ))));
    await t.pumpAndSettle();
    await t.tap(find.text('Tools'));
    await t.pumpAndSettle();
    final l = L10n.of(t.element(find.byType(SimpleDialog)));
    expect(find.textContaining(l.toolSearchModelMissing), findsOneWidget);
    expect(find.textContaining(l.toolNoBook), findsWidgets);
    expect(find.textContaining(l.aiToolBookContentSearchDescription),
        findsOneWidget);
    final choose = find.text(l.bookAgentTitle);
    await t.ensureVisible(choose);
    await t.pumpAndSettle();
    await t.tap(choose);
    await t.pumpAndSettle();
    await t.tap(find.text('Offline · child'));
    await t.pumpAndSettle();
    expect(SearchAgent.book.routeFor('one'), _route);
    expect(SearchAgent.book.routeFor('two'), isNull);
    expect(find.textContaining(l.toolSearchModelMissing), findsNothing);
    expect(find.textContaining(l.aiToolBookContentSearchDescription),
        findsOneWidget);
    expect(SessionTools('one').web, isFalse);
    expect(SearchAgent.web.route, isNull);
  });

  testWidgets(
      'the permission hint fixes settings without enabling another chat or sending anything',
      (t) async {
    final session = SessionTools('one');
    var edits = 0;
    var configured = 0;
    Future<L10n> show() async {
      await t.pumpWidget(_app(ChatWebPermissionHint(
          tools: session,
          enabled: true,
          onChanged: () => configured++,
          onEditTools: () => edits++)));
      await t.pumpAndSettle();
      return L10n.of(t.element(find.byType(ChatWebPermissionHint)));
    }

    final l = await show();
    expect(find.text(l.chatWebServiceOff), findsOneWidget);
    await const TavilySettings(enabled: true).save();
    await show();
    expect(find.text(l.chatWebServiceKey), findsOneWidget);
    await const TavilySettings(enabled: true, url: 'file:///path').save();
    await show();
    expect(find.text(l.chatWebServiceUrl), findsOneWidget);
    await const TavilySettings(enabled: true, url: 'https://example.invalid')
        .save();
    await show();
    await t.tap(find.text(l.chatWebAgentNeeded));
    await t.pumpAndSettle();
    expect(find.text(l.webAgentTitle), findsOneWidget);
    await t.tap(find.text('Offline · child'));
    await t.pumpAndSettle();
    expect(configured, 1);
    expect(SearchAgent.web.routeFor('one'), _route);
    expect(SearchAgent.web.routeFor('two'), isNull);
    expect(session.web, isFalse);
    await session.setWeb(true);
    await show();
    expect(find.text(l.chatWebAllowed), findsOneWidget);
    expect(SessionTools('two').web, isFalse);
    await session.setAllOff(true);
    await show();
    await t.tap(find.text(l.chatWebToolsOff));
    expect(edits, 1);
    expect(SearchAgent.book.route, isNull);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'book and web receipts keep evidence types, paths and outcomes separate',
      (t) async {
    await t.binding.setSurfaceSize(const Size(330, 640));
    addTearDown(() => t.binding.setSurfaceSize(null));
    Future<L10n> show(Map data, {bool web = false, String? error}) async {
      final step = ParsedToolStep(
          name: web ? 'web_search' : _search,
          status: error == null ? 'success' : 'failed',
          error: error,
          output: error == null ? jsonEncode({'data': data}) : null);
      expect(collapsibleTool(step), isFalse);
      await t.pumpWidget(_app(ToolStepTile(step: step)));
      await t.pumpAndSettle();
      return L10n.of(t.element(find.byType(ToolStepTile)));
    }

    const book = {
      'source': 'book',
      'bookId': 9,
      'bookTitle': 'Field guide',
      'rounds': 3,
      'modes': ['keyword', 'lexical', 'hybrid'],
      'reusedClues': true,
      'results': [
        {
          'source': 3,
          'chapterTitle': 'Flood',
          'matches': [
            {'match': 'Head east.'}
          ]
        }
      ]
    };
    final l = await show(book);
    expect(find.textContaining(l.searchCluesReused), findsOneWidget);
    expect(find.textContaining(l.searchRoundCount(1, 3)), findsOneWidget);
    expect(
        find.textContaining(
            '${l.lookupPathKeyword} → ${l.lookupPathLexical} → ${l.lookupPathHybrid}'),
        findsOneWidget);
    await t.tap(find.text('${l.searchBookEvidence} · 1'));
    await t.pumpAndSettle();
    expect(
        find.text('[3] Flood\nHead east.', findRichText: true), findsOneWidget);
    expect(find.byIcon(Icons.open_in_new), findsNothing);
    for (final web in [false, true]) {
      final data = {
        'source': web ? 'web' : 'book',
        if (!web) 'bookId': 9,
        'results': []
      };
      await show(data, web: web);
      expect(find.textContaining(web ? l.tavilyEmpty : l.searchBookEmpty),
          findsOneWidget);
      await show({...data, 'outcome': 'filtered'}, web: web);
      expect(find.textContaining(l.searchFiltered), findsOneWidget);
      await show({}, web: web, error: 'timeout');
      expect(find.textContaining(l.searchTimedOut), findsOneWidget);
    }
    await show(book, web: true);
    expect(find.textContaining(l.searchDelegateFailed), findsOneWidget);
    expect(find.byIcon(Icons.open_in_new), findsNothing);
    expect(t.takeException(), isNull);
  });
}
