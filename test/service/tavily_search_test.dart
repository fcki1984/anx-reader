import 'package:anx_reader/service/ai/session_tools.dart';
import 'dart:convert';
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
    final context = AiToolContext(ref: _Ref());
    expect(
        AiToolRegistry.defaultEnabledToolIds(), isNot(contains('web_search')));
    expect(AiToolRegistry.buildTools(context, ['web_search']), isEmpty);
    await const TavilySettings(
            enabled: true,
            url: 'https://proxy.example.net',
            apiKey: 'local-key')
        .save();
    expect(AiToolRegistry.buildTools(context, []), isEmpty);
    expect(AiToolRegistry.buildTools(context, [], allowWeb: true).single.name,
        'web_search');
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
    expect(requests.length, 3);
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
            }
          ],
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
    expect((chat.first['tools'] as List).single['name'], 'web_search');
    expect(jsonEncode(chat), isNot(contains('search-key')));
    expect(jsonEncode(chat), isNot(contains('private-service')));
    expect(jsonEncode(chat.last), contains('https://example.net/fable'));
    expect(search.single, {'query': 'fables', 'max_results': 5});
    final step = parseReasoningContent(result).toolSteps.single;
    expect(step.name, 'web_search');
    expect(step.status, 'success');
    expect(jsonDecode(step.output!)['data']['source'], 'web');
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
