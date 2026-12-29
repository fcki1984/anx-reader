import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'dart:async';
import 'dart:convert';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/search/delegated_search_tool.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:langchain_core/chat_models.dart';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/tavily_search.dart';
import 'package:anx_reader/service/ai/langchain_ai_config.dart';
import 'package:anx_reader/service/ai/langchain_registry.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/tool_step_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Ref extends Fake implements WidgetRef {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test('only local opt-in registers web search, even with no other tools',
      () async {
    final context = AiToolContext(ref: _Ref(), sessionId: 'web');
    expect(
        AiToolRegistry.defaultEnabledToolIds(), isNot(contains('web_search')));
    expect(AiToolRegistry.buildTools(context, ['web_search']), isEmpty);
    await const TavilySettings(
            enabled: true,
            url: 'https://proxy.example.net',
            apiKey: 'local-key')
        .save();
    expect(AiToolRegistry.buildTools(context, []), isEmpty);
    await SessionTools('web').setWeb(true);
    expect(AiToolRegistry.buildTools(context, [], allowWeb: true), isEmpty);
    Prefs().saveAiProviders([
      const AiProvider(
          id: 'main',
          title: 'Main',
          model: 'main',
          models: ['child'],
          url: 'https://example.invalid',
          protocol: AiProtocol.responses,
          apiKeys: [AiApiKey(id: 'test', key: 'dummy')])
    ]);
    await SearchAgent.web
        .select(const AiRoute(providerId: 'main', model: 'child'));
    expect(AiToolRegistry.buildTools(context, [], allowWeb: true).single.name,
        'web_search');
    await SessionTools('web').setAllOff(true);
    expect(AiToolRegistry.buildTools(context, [], allowWeb: true), isEmpty);
    await SessionTools('web').setAllOff(false);
    await SessionTools('web').setWeb(false);
    expect(AiToolRegistry.buildTools(context, [], allowWeb: true), isEmpty);
    expect(SearchAgent.web.provider!.model, 'child');
    await SessionTools('web').setWeb(true);
    await SearchAgent.web
        .select(const AiRoute(providerId: 'main', model: 'removed'));
    expect(AiToolRegistry.buildTools(context, [], allowWeb: true), isEmpty);
    final backup = await Prefs().buildPrefsBackupMap();
    expect(backup.containsKey('localTavily'), isFalse);
    await Prefs().applyPrefsBackupMap({
      'localTavily': {'type': 'string', 'value': 'corrupt'},
    });
    expect(TavilySettings.load().apiKey, 'local-key');
    final tool = TavilySearchTool();
    await const TavilySettings().save();
    expect(AiToolRegistry.buildTools(context, []), isEmpty);
    await expectLater(tool.run({'query': 'Prince'}), throwsStateError);
  });

  test('normalizes Tavily URLs and rejects malformed service configurations',
      () {
    for (final suffix in ['', '/', '/search', '/search/']) {
      expect(
          TavilySettings(url: 'https://example.net/v1$suffix')
              .endpoint
              .toString(),
          'https://example.net/v1/search');
    }
    for (final url in [
      'http://example.net',
      'https://invalid host/',
      'https://key@host/',
      'https://host?key=value',
      'https://host#fragment',
      'file:///path'
    ]) {
      expect(TavilySettings(url: url).endpoint, isNull);
    }
    expect(const TavilySettings(enabled: true).available, isFalse);
    expect(const TavilySettings(enabled: true, apiKey: 'local-key').available,
        isTrue);
    expect(const TavilySettings(enabled: true, apiKey: 'line\nbreak').available,
        isFalse);
  });

  test(
      'explicit draft test sends only a fixed query and never grants permission',
      () async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = old);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final service = 'http://127.0.0.1:${server.port}/proxy';
    final requests = <Object?>[];
    server.listen((request) async {
      requests.add([
        request.uri.path,
        request.headers.value(HttpHeaders.authorizationHeader),
        jsonDecode(await utf8.decoder.bind(request).join()),
      ]);
      request.response.write('{"results":[]}');
      await request.response.close();
    });
    final draft = TavilySettings(url: service, apiKey: 'draft-key');
    await TavilySearchTool.testConnection(draft);
    expect(requests, [
      [
        '/proxy/search',
        'Bearer draft-key',
        {'query': 'Anx Reader', 'max_results': 5}
      ]
    ]);
    expect(Prefs().prefs.containsKey('localTavily'), isFalse);
    expect(TavilySettings.load().available, isFalse);
  });

  test(
      'posts only keywords and limit, sanitizes results and protects credentials',
      () async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = old);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final service = 'http://127.0.0.1:${server.port}/proxy';
    final requests = <HttpRequest>[];
    final bodies = <Object?>[];
    server.listen((request) async {
      requests.add(request);
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      bodies.add(body);
      final response = request.response;
      if (body['query'] == 'redirect') {
        response.statusCode = HttpStatus.temporaryRedirect;
        response.headers.set(HttpHeaders.locationHeader, '$service/forwarded');
      } else if (body['query'] == 'fail') {
        response.statusCode = HttpStatus.forbidden;
        response.write('local-key');
      } else if (body['query'] == 'unsafe') {
        response.write(jsonEncode({
          'results': [
            {'title': 'unsafe', 'url': 'file:///tmp/other'}
          ]
        }));
      } else {
        response.add(utf8.encode(jsonEncode({
          'answer': 'unrequested',
          'results': [
            {
              'title': 'Fox',
              'url': 'https://example.net/fox',
              'content': '狐狸',
              'raw_content': 'unrequested'
            },
            {'url': 'https://example.net/fox'},
            {'url': 'file:///tmp/other'},
            {'url': 'https://example.net/key', 'content': 'local-key'},
            {'url': 'javascript:alert()'},
          ],
        })));
      }
      await response.close();
    });
    await TavilySettings(enabled: true, url: service, apiKey: 'local-key')
        .save();
    final tool = TavilySearchTool();
    for (final input in [
      {'query': 'fox', 'notes': 'private'},
      {'query': 'a' * 121},
      {'query': 'address@example.net'},
      {'query': 'line\nbreak'},
    ]) {
      await expectLater(tool.run(input), throwsFormatException);
    }
    expect(requests, isEmpty);
    final result = await tool.tool.invoke({'query': '  小王子 狐狸 '});
    expect(requests.single.method, 'POST');
    expect(requests.single.uri.toString(), '/proxy/search');
    expect(requests.single.headers.value(HttpHeaders.authorizationHeader),
        'Bearer local-key');
    expect(bodies.single, {'query': '小王子 狐狸', 'max_results': 5});
    expect(jsonDecode(result as String)['data'], {
      'source': 'web',
      'results': [
        {'title': 'Fox', 'url': 'https://example.net/fox', 'snippet': '狐狸'},
      ],
    });
    for (final term in ['redirect', 'fail']) {
      final failed = await tool.tool.invoke({'query': term});
      expect(jsonDecode(failed as String)['status'], 'error');
      expect(failed, isNot(contains('local-key')));
      expect(failed, isNot(contains(service)));
    }
    expect(await tool.run({'query': 'unsafe'}),
        {'source': 'web', 'results': [], 'filtered': true});
    expect(requests.length, 4);
  });

  test('Responses chat uses the registered tool and preserves link metadata',
      () async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = old);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final host = 'http://127.0.0.1:${server.port}';
    final chat = <Map>[];
    final child = <Map>[];
    final search = <Map>[];
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      final response = request.response;
      response.headers.contentType = ContentType.json;
      if (request.uri.path == '/private-service/search') {
        search.add(body);
        response.write(jsonEncode({
          'results': [
            {
              'title': 'Fable',
              'url': 'https://example.net/fable',
              'content': 'A fable'
            },
            {
              'title': 'Noise',
              'url': 'https://example.net/noise',
              'content': 'not-for-parent'
            }
          ],
        }));
      } else if (body['model'] == 'child') {
        child.add(body);
        response.write(jsonEncode({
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
      } else {
        chat.add(body);
        response.write(jsonEncode({
          'status': 'completed',
          'output': [
            if (chat.length == 1)
              {
                'type': 'function_call',
                'id': 'fc_1',
                'call_id': 'call_1',
                'name': 'web_search',
                'arguments': jsonEncode({'query': 'fables'}),
              }
            else
              {
                'type': 'message',
                'role': 'assistant',
                'content': [
                  {
                    'type': 'output_text',
                    'text': '[Fable](https://example.net/fable)'
                  }
                ],
              }
          ]
        }));
      }
      await response.close();
    });
    Prefs().enabledAiToolIds = [];
    await TavilySettings(
            enabled: true, url: '$host/private-service', apiKey: 'search-key')
        .save();
    await SessionTools('web').setWeb(true);
    Prefs().saveAiProviders([
      AiProvider(
          id: 'fixture',
          title: 'Fixture',
          model: 'child',
          url: '$host/v1/responses',
          protocol: AiProtocol.responses,
          apiKeys: const [AiApiKey(id: 'test', key: 'dummy')])
    ]);
    await SearchAgent.web
        .select(const AiRoute(providerId: 'fixture', model: 'child'));
    addTearDown(SearchAgent.delegates.dispose);
    final pipeline =
        LangchainAiRegistry(_Ref(), sessionId: 'web').resolveByProtocol(
            AiProtocol.responses,
            LangchainAiConfig(
              identifier: 'local',
              model: 'test',
              apiKey: 'model-key',
              baseUrl: '$host/v1',
            ),
            useAgent: true);
    final result = await CancelableLangchainRunner()
        .streamAgent(
          model: pipeline.model,
          tools: pipeline.tools,
          systemMessage: pipeline.systemMessage,
          history: [],
          input: 'Look up fables. My private note stays in this chat.',
          maxIterations: 2,
        )
        .last;
    expect(chat, hasLength(2));
    expect(child.single['tools'], isNull);
    expect(jsonEncode(child), contains('not-for-parent'));
    expect(jsonEncode(child), isNot(contains('My private note')));
    expect(jsonEncode(chat), isNot(contains('not-for-parent')));
    expect((chat.first['tools'] as List).map((tool) => tool['name']),
        unorderedEquals(['web_search', 'load_reading_skill']));
    expect(jsonEncode(chat), isNot(contains('search-key')));
    expect(jsonEncode(chat), isNot(contains('private-service')));
    expect(jsonEncode(chat.last), contains('https://example.net/fable'));
    expect(search.single, {'query': 'fables', 'max_results': 5});
    final step = parseReasoningContent(result).toolSteps.single;
    expect(step.name, 'web_search');
    expect(step.status, 'success');
    final data = jsonDecode(step.output!)['data'];
    expect(data['source'], 'web');
    expect(data['rounds'], 1);
    expect(data['results'], hasLength(1));
    expect(data['modes'], isNull);
    expect(data['reusedClues'], isNull);
  });

  test(
      'delegates on an implicit question without exposing parent state or tools',
      () async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = old);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final host = 'http://127.0.0.1:${server.port}';
    final provider = AiProvider(
        id: 'local',
        title: 'Fixture',
        protocol: AiProtocol.responses,
        model: 'parent',
        models: ['child'],
        url: '$host/v1/responses',
        apiKeys: const [AiApiKey(id: '1', key: 'test')]);
    Prefs()
      ..saveAiProviders([provider])
      ..aiCustomSystemPrompt = 'role-parent-only'
      ..enabledAiToolIds = [
        'personal_memory',
        'notes_search',
        'companion_catalog',
        'manage_chats',
        'book_content_search'
      ];
    await TavilySettings(enabled: true, url: host).save();
    const route = AiRoute(providerId: 'local', model: 'child');
    await SearchAgent.web.select(route);
    await SearchAgent.book.select(route);
    addTearDown(SearchAgent.delegates.dispose);
    final settings = SessionTools('main');
    await settings.setWeb(true);
    final parents = <Map>[];
    final children = <Map>[];
    final queries = <String>[];
    final received = Completer<void>();
    final proceed = Completer<void>();
    server.listen((request) async {
      final data = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      final response = request.response;
      response.headers.contentType = ContentType.json;
      if (request.uri.path == '/search') {
        queries.add(data['query']);
        response.write(jsonEncode({
          'results': [
            {
              'title': 'News',
              'url': 'https://example.net/${queries.length}',
              'content': queries.length == 1
                  ? 'discarded material'
                  : 'confirmed evidence'
            }
          ]
        }));
      } else {
        Map answer(String text) => {
              'type': 'message',
              'role': 'assistant',
              'content': [
                {'type': 'output_text', 'text': text}
              ]
            };
        late Map output;
        if (data['model'] == 'child') {
          children.add(data);
          if (children.length == 4) {
            received.complete();
            await proceed.future;
          }
          output = answer(switch (children.length) {
            1 => '{"query":"writer interview"}',
            2 => '{"select":[2]}',
            3 => '{"tool":"personal_memory","action":"add"}',
            _ => '{"query":"after cancel"}',
          });
        } else {
          parents.add(data);
          output = parents.length == 1
              ? {
                  'type': 'function_call',
                  'id': 'fc_1',
                  'call_id': 'call_1',
                  'name': 'web_search',
                  'arguments': jsonEncode({'query': 'writer news'}),
                }
              : answer('done');
        }
        response.write(jsonEncode({
          'status': 'completed',
          'output': [output]
        }));
      }
      await response.close();
    });
    var prepared = 0;
    Future<void> ask(String question) async {
      await aiGenerateStream([ChatMessage.humanText(question)],
          ref: _Ref(),
          sessionId: 'main',
          explicitProvider: provider,
          useAgent: true, prepareChat: (_, __) async {
        prepared++;
        return [
          ChatMessage.system('compaction-parent-only'),
          ChatMessage.humanText('prior-question-parent-only'),
          ChatMessage.ai('prior-answer-parent-only'),
          ChatMessage.humanText(question)
        ];
      }).drain<void>();
    }

    await ask('这位作者今年接受过访谈吗？');
    expect(prepared, 1);
    expect(parents, hasLength(2));
    expect(parents.first.toString(), contains('compaction-parent-only'));
    expect(parents.first.toString(), contains('role-parent-only'));
    expect(parents.last.toString(), contains('confirmed evidence'));
    expect(parents.last.toString(), isNot(contains('discarded material')));
    expect((parents.first['tools'] as List).map((t) => t['name']),
        contains('web_search'));
    expect(queries, ['writer news', 'writer interview']);
    expect(children, hasLength(2));
    for (final child in children) {
      expect(child['tools'], isNull);
      expect(child['prompt_cache_key'], isNull);
      expect(child['store'], isFalse);
      expect(child.toString(), isNot(contains('parent-only')));
      expect(child.toString(), isNot(contains('访谈吗')));
      expect(child.toString(), isNot(contains('https://example.net')));
      expect((child['input'] as List).where((m) => m['role'] == 'user'),
          hasLength(1));
    }
    await ask('只用本书，不要联网');
    expect((parents.last['tools'] as List? ?? []).map((t) => t['name']),
        isNot(contains('web_search')));
    final context = AiToolContext(
        ref: _Ref(), sessionId: 'main', sources: ChatBookSources(33));
    final book = DelegatedSearchTool(context, SearchAgent.book);
    await expectLater(
        book.run({'keyword': 'fiction', 'bookId': 12}), throwsFormatException);
    final web = DelegatedSearchTool(context, SearchAgent.web);
    await expectLater(web.run({'query': 'News', 'task': 'private text'}),
        throwsFormatException);
    await expectLater(web.run({'query': 'next'}), throwsFormatException);
    expect(children, hasLength(3));
    expect(jsonEncode(children.last), contains('writer interview'));
    expect(parents, hasLength(3));
    final late = web.run({'query': 'stop'});
    final rejected = expectLater(late, throwsA(anything));
    await received.future.timeout(const Duration(seconds: 5));
    await settings.setWeb(false);
    proceed.complete();
    await rejected;
    expect(queries, ['writer news', 'writer interview', 'next', 'stop']);
    expect(children, hasLength(4));
    expect(parents, hasLength(3));
  });

  testWidgets('service changes clear the saved key, settings require opt-in',
      (tester) async {
    await const TavilySettings(apiKey: 'local-key').save();
    await tester.pumpWidget(_app(const TavilySearchPage()));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isFalse);
    await tester.enterText(
        find.byType(TextFormField).first, 'https://example.net/api');
    expect(
        tester.widget<TextField>(find.byType(TextField).last).controller!.text,
        isEmpty);
    await tester.tap(find.byType(SwitchListTile));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(TavilySettings.load().available, isTrue);
    expect(TavilySettings.load().apiKey, isEmpty);
  });

  testWidgets(
      'every new search destination clears both draft key and permission',
      (tester) async {
    await const TavilySettings(enabled: true, apiKey: 'original').save();
    await tester.pumpWidget(_app(const TavilySearchPage()));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).last, 'edited');
    await tester.enterText(
        find.byType(TextFormField).first, 'https://other.test/api');
    await tester.pumpAndSettle();
    expect(
        find.textContaining('Search terms go to  other.test'), findsOneWidget);
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        false);
    expect(
        tester.widget<TextField>(find.byType(TextField).last).controller!.text,
        isEmpty);
    await tester.enterText(find.byType(TextFormField).first, 'file:///path');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(TavilySettings.load().apiKey, 'original');
  });

  testWidgets('history shows separately labelled, validated web links',
      (tester) async {
    final output = jsonEncode({
      'data': {
        'source': 'web',
        'results': [
          {'title': 'Fox', 'url': 'https://www.example.net/fox'},
          {'title': 'Unsafe', 'url': 'file:///tmp/notes'},
        ]
      }
    });
    await tester.pumpWidget(_app(Scaffold(
        body: ToolStepTile(
            step: ParsedToolStep(
      name: 'web_search',
      status: 'success',
      output: output,
    )))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Web sources · 1'));
    await tester.pumpAndSettle();
    expect(find.text('Fox'), findsOneWidget);
    expect(find.text('www.example.net'), findsOneWidget);
    final l = L10n.of(tester.element(find.byType(ToolStepTile)));
    expect(find.text(l.searchWebEvidence), findsOneWidget);
    expect(find.textContaining(l.searchBookEvidence), findsNothing);
    expect(find.byIcon(Icons.open_in_new), findsOneWidget);
    expect(find.text('Unsafe'), findsNothing);
    expect(tester.widget<ListTile>(find.byType(ListTile)).onTap, isNotNull);
  });
}

Widget _app(Widget home) => MaterialApp(
      locale: const Locale('en'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: home,
    );
