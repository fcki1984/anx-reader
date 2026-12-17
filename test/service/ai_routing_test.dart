import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/translate/ai.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_ocr_service.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/ai_key_rotator.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/prompt_generate.dart';
import 'package:anx_reader/service/ai/responses_chat_model.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain/langchain.dart';
import 'package:langchain_openai/langchain_openai.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _provider = AiProvider(
  id: 'example',
  title: 'Local',
  url: 'http://127.0.0.1:1/openai/v1/responses/',
  protocol: AiProtocol.openai,
  model: 'default',
  models: ['default', 'fast', 'image', 'image '],
  modelProtocols: {'image': 'responses'},
  apiKeys: [AiApiKey(id: 'k', key: 'dummy')],
);

AiRoute _route(String model) => AiRoute(providerId: 'example', model: model);

class _Runner extends CancelableLangchainRunner {
  final models = <BaseChatModel>[];
  final prompts = <String>[];
  void Function()? duringRequest;

  @override
  Stream<String> stream(
      {required BaseChatModel model, required PromptValue prompt}) async* {
    models.add(model);
    prompts.add(prompt.toString());
    duringRequest?.call();
    yield 'done';
  }
}

void main() {
  test(
      'sessions rotate across enabled keys and never reuse a removed credential',
      () {
    const keys = [
      AiApiKey(id: '1', key: 'first'),
      AiApiKey(id: '2', key: 'second')
    ];
    final provider = _provider.copyWith(id: 'session-key-test', apiKeys: keys);
    expect(AiKeyRotator.getNextKey(provider, sessionId: 'a'), 'first');
    expect(AiKeyRotator.getNextKey(provider, sessionId: 'b'), 'second');
    expect(AiKeyRotator.getNextKey(provider, sessionId: 'b'), 'second');
    expect(AiKeyRotator.getNextKey(provider, sessionId: 'a'), 'first');
    expect(
        AiKeyRotator.getNextKey(provider.copyWith(apiKeys: [keys.last]),
            sessionId: 'a'),
        'second');
    expect(
        AiKeyRotator.getNextKey(provider.copyWith(apiKeys: []), sessionId: 'a'),
        isNull);
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer container;
  late SharedPreferences store;
  final input = [ChatMessage.humanText('test')];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    store = Prefs().prefs;
    container = ProviderContainer();
    addTearDown(container.dispose);
    Prefs().saveAiProviders([_provider]);
    Prefs().selectedAiService = _provider.id;
  });

  test('organizing notes keeps its existing model and reasoning effort',
      () async {
    await store.setString(
        'aiRoute_summary', jsonEncode(_route('fast').toJson()));
    await store.setString('aiEffort_summary', 'low');
    final provider = resolveAiProvider([_provider], AiScenario.notesDigest);
    expect(provider?.model, 'fast');
    expect(provider?.reasoningEffort, AiReasoningEffort.low);
  });

  for (final (scenario, model, tool) in [
    (AiScenario.mindmap, 'fast', 'mindmap_draw'),
    (AiScenario.cards, 'image', 'study_cards'),
  ]) {
    test('${scenario.name} sends only its permitted notes renderer', () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previous);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <Map<String, dynamic>>[];
      server.listen((request) async {
        requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
        request.response.headers.contentType = ContentType.json;
        final arguments = scenario == AiScenario.mindmap
            ? {'title': 'Ferry', 'hierarchicalList': '- River\n  - Bell'}
            : {
                'title': 'Ferry',
                'cards': [
                  {'question': 'Where?', 'answer': 'River'},
                  {'question': 'What sound?', 'answer': 'Bell'},
                ],
              };
        request.response.write(jsonEncode({
          'status': 'completed',
          if (requests.length == 1)
            'output': [
              {
                'type': 'function_call',
                'id': 'fc_1',
                'call_id': 'call_1',
                'name': tool,
                'arguments': jsonEncode(arguments),
              }
            ]
          else
            'output_text': '- Bell',
        }));
        await request.response.close();
      });
      Prefs().saveAiProviders([
        _provider.copyWith(
          url: 'http://127.0.0.1:${server.port}/v1/responses',
          protocol: AiProtocol.responses,
        ),
      ]);
      Prefs().aiCustomSystemPrompt = 'unrelated-chat-preference';
      await setAiRoute(scenario, _route(model));
      final prompt = (scenario == AiScenario.mindmap
              ? generatePromptMindmap()
              : generatePromptStudyCards())
          .buildString();
      expect(prompt, contains(tool));
      expect(prompt, contains('Markdown'));
      expect(prompt, isNot(contains('current_chapter_content')));
      expect(prompt, isNot(contains('notes_search')));
      Future<String> render(String sessionId) => aiGenerateStream(
            [ChatMessage.humanText('$prompt\nRiver ferry bell')],
            sessionId: sessionId,
            scenario: scenario,
          ).last;

      final step =
          parseReasoningContent(await render('enabled')).toolSteps.single;
      expect(step.name, tool);
      expect(step.status, 'success');
      final result = jsonDecode(step.output!);
      expect(result['status'], 'ok');
      final data = result['data'];
      if (scenario == AiScenario.mindmap) {
        expect(data['root']['children'].single['children'].single['label'],
            'Bell');
      } else {
        expect(data['cards'].last['answer'], 'Bell');
      }
      expect(requests, hasLength(2));
      for (final body in requests) {
        expect((body['tools'] as List).single['name'], tool);
      }
      expect(
          requests.last['input'].toString(), contains('function_call_output'));

      await SessionTools('quiet').setEnabled(tool, false);
      expect(await render('quiet'), '- Bell');
      Prefs().enabledAiToolIds =
          Prefs().enabledAiToolIds.where((id) => id != tool).toList();
      expect(await render('enabled'), '- Bell');
      expect(requests, hasLength(4));
      for (final body in requests.skip(2)) {
        expect(body['tools'], isNull);
      }
      for (final body in requests) {
        expect(body['model'], model);
        expect(jsonEncode(body), isNot(contains('unrelated-chat-preference')));
      }
    });
  }

  for (final protocol in [AiProtocol.responses, AiProtocol.openai]) {
    test(
        'same model uses low for translation and high for note digests via ${protocol.name}',
        () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previous);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <Map<String, dynamic>>[];
      server.listen((request) async {
        requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
        if (protocol == AiProtocol.responses) {
          request.response.headers.contentType = ContentType.json;
          request.response
              .write(jsonEncode({'status': 'completed', 'output_text': 'ok'}));
        } else {
          request.response.headers.contentType =
              ContentType('text', 'event-stream');
          request.response.write(
              'data: {"id":"abc","object":"chat.completion.chunk","created":1,"model":"default","choices":[{"index":0,"delta":{"role":"assistant","content":"ok"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n');
        }
        await request.response.close();
      });
      Prefs().saveAiProviders([
        _provider.copyWith(
            protocol: protocol,
            reasoningEffort: AiReasoningEffort.high,
            url: 'http://127.0.0.1:${server.port}/v1')
      ]);
      await store.setString('aiPrompt_translate', 'Translate {text}');
      await store.setString('aiPrompt_fullTextTranslate', 'Translate {text}');
      await setScenarioEffort(AiScenario.translate, AiReasoningEffort.low);
      await setScenarioEffort(AiScenario.notesDigest, AiReasoningEffort.high);
      for (final full in [false, true]) {
        final response = await AiTranslateProvider()
            .translateStream(
                'hello', LangListEnum.english, LangListEnum.simplifiedChinese,
                isFullText: full)
            .last;
        expect(response, 'ok');
      }
      await aiGenerateStream(input, scenario: AiScenario.notesDigest)
          .drain<void>();
      await setScenarioEffort(AiScenario.translate, AiReasoningEffort.auto);
      await aiGenerateStream(input,
              scenario: AiScenario.translate, route: _route('default'))
          .drain<void>();
      await setScenarioEffort(AiScenario.translate, null);
      await aiGenerateStream(input, scenario: AiScenario.translate)
          .drain<void>();
      expect(requests.map((r) => r['model']), everyElement('default'));
      final responses = protocol == AiProtocol.responses;
      expect(
          requests.map((r) =>
              responses ? (r['reasoning']?['effort']) : r['reasoning_effort']),
          ['low', 'low', 'high', null, 'high']);
      expect(
          requests[3].containsKey(responses ? 'reasoning' : 'reasoning_effort'),
          isFalse);
      expect(getAiRoute(AiScenario.translate), isNull);
      expect(loadAiProviders().single.reasoningEffort, AiReasoningEffort.high);
    });
  }

  test('pins legacy translation and OCR once without changing non-AI settings',
      () async {
    final old = _provider.toJson()
      ..remove('models')
      ..remove('modelProtocols');
    Prefs().saveAiProviders([old]);
    Prefs().aiTranslateProviderId = 'example';
    Prefs().aiVisionProviderId = 'example';
    await store.setString('readerTheme', 'night');
    final original = store.getString('aiProviders');
    expect(container.read(aiProvidersProvider).single.availableModels,
        ['default']);
    expect(store.getString('aiProviders'), original);
    expect(getAiRoute(AiScenario.ocr), _route('default'));
    expect(getAiRoute(AiScenario.translate), _route('default'));
    container
        .read(aiProvidersProvider.notifier)
        .updateProvider(_provider.copyWith(model: 'fast'));
    expect(
        resolveAiProvider(loadAiProviders(), AiScenario.chat)?.model, 'fast');
    expect(
        resolveAiProvider(loadAiProviders(), AiScenario.ocr)?.model, 'default');
    await setAiRoute(AiScenario.translate, null);
    expect(resolveAiProvider(loadAiProviders(), AiScenario.translate)?.model,
        'fast');
    expect(store.getString('readerTheme'), 'night');
  });

  test('round trip keeps per-model protocol and temporary choices isolated',
      () async {
    final providers = loadAiProviders();
    expect(providers.single.availableModels, ['default', 'fast', 'image']);
    await setAiRoute(AiScenario.ocr, _route('image'));
    await setAiRoute(AiScenario.translate, _route('fast'));
    final runner = _Runner();
    await aiGenerateStream(input, runner: runner, route: _route('image'))
        .drain<void>();
    await aiGenerateStream(input, runner: runner).drain<void>();
    expect(runner.models.first, isA<ResponsesChatModel>());
    expect(runner.models.last, isA<ChatOpenAI>());
    expect(resolveAiProvider(providers, AiScenario.ocr)?.protocol,
        AiProtocol.responses);
    expect(resolveAiProvider(providers, AiScenario.translate)?.model, 'fast');
    expect(loadAiProviders().single, _provider);
  });

  test(
      'deleted, malformed or disabled choices never silently use another service',
      () async {
    final runner = _Runner();
    Prefs().saveAiConfig('example', {'api_key': 'obsolete', 'model': 'old'});
    for (final route in [
      _route('removed'),
      const AiRoute(providerId: 'absent', model: 'default')
    ]) {
      await setAiRoute(AiScenario.chat, route);
      await expectLater(aiGenerateStream(input, runner: runner),
          emitsError(isA<StateError>()));
    }
    await store.setString('aiRoute_chat', '{');
    expect(resolveAiProvider(loadAiProviders(), AiScenario.chat), isNull);
    await setAiRoute(AiScenario.chat, null);
    Prefs().saveAiProviders([_provider.copyWith(enabled: false)]);
    await expectLater(
        aiGenerateStream(input, runner: runner), emitsError(isA<StateError>()));
    expect(runner.models, isEmpty);
  });

  test('an in-flight background call cannot restore a removed key or provider',
      () async {
    final runner = _Runner()
      ..duringRequest = () => Prefs()
          .saveAiProviders([_provider.copyWith(model: 'fast', apiKeys: [])]);
    await aiGenerateStream(input, runner: runner).drain<void>();
    expect(loadAiProviders().single.model, 'fast');
    expect(loadAiProviders().single.apiKeys, isEmpty);
    Prefs().saveAiProviders([_provider]);
    runner.duringRequest = () => Prefs().saveAiProviders([]);
    await aiGenerateStream(input, runner: runner).drain<void>();
    expect(loadAiProviders(), isEmpty);
    expect(store.getString('aiProviders'), '[]');
  });

  test('one broken entry does not erase its neighbors even on edit', () async {
    final raw = jsonEncode([_provider, {}, false]);
    await store.setString('aiProviders', raw);
    expect(container.read(aiProvidersProvider).single, _provider);
    expect(store.getString('aiProviders'), raw);
    container.read(aiProvidersProvider.notifier).deleteApiKey('example', 'k');
    expect(loadAiProviders().single.apiKeys, isEmpty);
    expect(Prefs().getAiProviders().skip(1), [{}, false]);
    await store.setString('aiProviders', 'bad');
    container.read(aiProvidersProvider.notifier).refresh();
    expect(container.read(aiProvidersProvider), isEmpty);
    expect(store.getString('aiProviders'), 'bad');
    expect(
        () =>
            container.read(aiProvidersProvider.notifier).addProvider(_provider),
        throwsFormatException);
    expect(store.getString('aiProviders'), 'bad');
    await store.setBool('aiProviders', false);
    expect(loadAiProviders(), isEmpty);
    expect(store.get('aiProviders'), false);
  });

  test('OCR uses Responses and conversational instructions stay out of OCR',
      () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Map<String, dynamic>>[];
    server.listen((request) async {
      expect(request.uri.toString(), '/openai/v1/responses?route=test');
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      request.response.headers.contentType = ContentType.json;
      request.response
          .write(jsonEncode({'status': 'completed', 'output_text': 'ok'}));
      await request.response.close();
    });
    Prefs().saveAiProviders([
      _provider.copyWith(
          url:
              'http://127.0.0.1:${server.port}/openai/v1/responses/?route=test')
    ]);
    Prefs().aiCustomSystemPrompt = 'reader-preference';
    await setAiRoute(AiScenario.ocr, _route('image'));
    await setAiRoute(AiScenario.notesDigest, _route('image'));
    expect(
        await AiOcrService.recognizeImageStream(Uint8List.fromList([1, 2, 3]))
            .last,
        'ok');
    await aiGenerateStream(input, scenario: AiScenario.notesDigest)
        .drain<void>();
    expect(requests.first['model'], 'image');
    expect(requests.first['store'], isFalse);
    expect(jsonEncode(requests.first), contains('input_image'));
    expect(jsonEncode(requests.first), isNot(contains('reader-preference')));
    expect(jsonEncode(requests.last), isNot(contains('reader-preference')));
  });
}
