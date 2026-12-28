import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai_provider_list_page.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/chat_image_target.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/langchain_ai_config.dart';
import 'package:anx_reader/service/ai/langchain_registry.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/pdf_ocr/vision_ocr.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/service/ai/ai_failure.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain/langchain.dart';
import 'package:shared_preferences/shared_preferences.dart';

typedef _Json = Map<String, dynamic>;
const _id = 'shared';
const _session = 'fixture-session';
const _protocols = {
  '读书': 'openai',
  'response': 'responses',
  'haiku': 'anthropic',
  'gem': 'gemini',
};
const _local = AiProvider(
    id: _id,
    title: 'Local',
    url: 'http://127.0.0.1:1/v1',
    model: '读书',
    protocol: AiProtocol.openai,
    apiKeys: [AiApiKey(id: 'k', key: 'local-fixture-key')]);

class _Ref extends Fake implements WidgetRef {
  final container = ProviderContainer();
  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

class _LoopbackOnly extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..findProxy = (uri) {
          if (uri.host != '127.0.0.1') {
            throw StateError('Non-loopback destination');
          }
          return 'DIRECT';
        };
}

_Json _catalog(int revision, String address) => {
      'revision': revision,
      'ai': {
        'activeProviderId': _id,
        'providers': [
          {
            'id': _id,
            'name': 'Library',
            'model': '读书',
            'models': _protocols.keys.toList(),
            'protocol': 'openai',
            'modelProtocols': _protocols,
            'contextLimit': 32000,
            'modelContextLimits': {'haiku': 12345},
            'baseUrl': address,
            'hasApiKey': false,
            'apiKey': 'never-persist-fixture',
          },
          {
            'id': 'off',
            'name': 'Disabled',
            'model': 'disabled',
            'enabled': false,
            'baseUrl': address
          },
        ],
        'routes': {
          'chat': {'id': _id, 'model': '读书'},
          'inline': {'id': _id, 'model': 'response'},
          'translate': {'id': _id, 'model': 'haiku'},
          'ocr': {'id': _id, 'model': 'gem'},
        },
        'scenes': {'title': null},
        'efforts': {'chat': 'high', 'translate': 'low'},
      },
    };

void _respond(HttpResponse out, String protocol, bool streaming) {
  out.headers.contentType =
      streaming ? ContentType('text', 'event-stream') : ContentType.json;
  void send(_Json data) {
    final raw = jsonEncode(data);
    out.write(streaming ? 'data: $raw\n\n' : raw);
  }

  switch (protocol) {
    case 'openai':
      send({
        'id': 'completion',
        'created': 123,
        'model': 'fixture',
        'object': streaming ? 'chat.completion.chunk' : 'chat.completion',
        'choices': [
          {
            'index': 0,
            'finish_reason': 'stop',
            (streaming ? 'delta' : 'message'): {
              'role': 'assistant',
              'content': 'ok'
            }
          }
        ]
      });
      if (streaming) out.write('data: [DONE]\n\n');
    case 'responses':
      final result = {
        'id': 'r',
        'status': 'completed',
        'object': 'response',
        'output': [
          {
            'type': 'message',
            'role': 'assistant',
            'content': [
              {'type': 'output_text', 'text': 'ok'}
            ]
          }
        ]
      };
      send(streaming
          ? {'type': 'response.completed', 'response': result}
          : result);
    case 'anthropic':
      final result = {
        'type': 'message',
        'id': 'msg',
        'role': 'assistant',
        'model': 'haiku',
        'content': [
          if (!streaming) {'type': 'text', 'text': 'ok'}
        ],
        'stop_reason': streaming ? null : 'end_turn',
        'usage': {'input_tokens': 2, 'output_tokens': 1}
      };
      if (!streaming) {
        send(result);
        return;
      }
      for (final data in [
        {'type': 'message_start', 'message': result},
        {
          'type': 'content_block_start',
          'index': 0,
          'content_block': {'type': 'text', 'text': ''}
        },
        {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'text_delta', 'text': 'ok'}
        },
        {'type': 'content_block_stop', 'index': 0},
        {
          'type': 'message_delta',
          'delta': {'stop_reason': 'end_turn'},
          'usage': {'output_tokens': 1}
        },
        {'type': 'message_stop'},
      ]) {
        out.write('event: ${data["type"]}\n');
        send(data);
      }
    case 'gemini':
      send({
        'candidates': [
          {
            'index': 0,
            'content': {
              'role': 'model',
              'parts': [
                {'text': 'ok'}
              ]
            },
            'finishReason': 'STOP'
          }
        ]
      });
    default:
      throw StateError('Unknown protocol');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _LoopbackOnly();
  late HttpServer server;
  late int revision;
  late String address;
  final generation = <String, Object>{};
  final outputModes = <String?>[];
  Completer<void>? waiting;
  final requests =
      <({String protocol, String model, bool streaming, _Json body})>[];
  final messages = [ChatMessage.humanText('synthetic-question')];

  setUp(() async {
    requests.clear();
    generation.clear();
    outputModes.clear();
    waiting = null;
    revision = 5;
    address = 'http://127.0.0.1:1/inert';
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final headers = request.headers;
      expect(headers.value('authorization'), 'Bearer fixture');
      if (request.uri.path == '/api/services/config') {
        request.response.headers.contentType = ContentType.json;
        final catalog = _catalog(revision, address);
        (catalog['ai']['providers'].first as Map).addAll(generation);
        request.response.add(utf8.encode(jsonEncode(catalog)));
      } else {
        expect(request.uri.toString(), '/api/services/model/$_id');
        expect(request.method, 'POST');
        expect(headers.value('x-anx-services-version'), revision.toString());
        expect(headers.value('x-anx-affinity'),
            sha256.convert(utf8.encode(_session)).toString());
        expect(headers.value('x-api-key'), isNull);
        expect(headers.value('x-goog-api-key'), isNull);
        final protocol = headers.value('x-anx-protocol')!;
        outputModes.add(headers.value('x-anx-output-mode'));
        final model =
            utf8.decode(base64Url.decode(headers.value('x-anx-model')!));
        final streaming = headers.value('x-anx-stream') == '1';
        final raw = await utf8.decoder.bind(request).join();
        expect(raw, contains('synthetic-question'));
        expect(raw, isNot(contains('fixture-key')));
        final body = jsonDecode(raw) as _Json;
        expect(_protocols[model], protocol);
        if (protocol != 'gemini') {
          expect(body['model'], model);
          expect(body['stream'] == true, streaming);
        } else {
          expect(body.containsKey('stream'), isFalse);
          expect(body['contents'], isA<List>());
        }
        requests.add((
          protocol: protocol,
          model: model,
          streaming: streaming,
          body: body
        ));
        if (waiting != null) {
          waiting!.complete();
          return;
        }
        _respond(request.response, protocol, streaming);
      }
      await request.response.close();
    });
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    await LibraryWorkspace.scheduleCloud({
      'url': 'http://127.0.0.1:${server.port}',
      'libraryId': 'lib',
      'generation': 'fresh',
      'deviceId': 'phone',
      'token': 'fixture',
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    await Prefs().prefs.setString('aiProviders', jsonEncode([_local]));
    await Prefs().prefs.setString('selectedAiService', _id);
  });
  tearDown(() async {
    await server.close(force: true);
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
  });

  Future<void> confirm() async =>
      CloudServiceProfile.confirm(await CloudServiceProfile.preview(), {'ai'});

  test(
      'confirmed generation settings reach all four SDKs and never leak into a same-id local provider',
      () async {
    generation.addAll({'temperature': 0.7, 'maxTokens': 777});
    await confirm();
    final catalog = loadAiProviders();
    final chat = resolveAiProvider(catalog, AiScenario.chat)!;
    expect(AiContextWindow.forProvider(chat).replyTokens, 777);
    expect(AiContextWindow.forProvider(chat).inputTokens, 32000 - 777);
    expect(const CompactionOptions(output: 4096).budgetFor(chat).output, 4096);
    expect(CloudAi.generation(_local).output, isNull);
    for (final (scene, field, temperature) in [
      (AiScenario.chat, 'max_completion_tokens', null),
      (AiScenario.inline, 'max_output_tokens', null),
      (AiScenario.translate, 'max_tokens', 0.7),
      (AiScenario.ocr, 'maxOutputTokens', 0.7),
    ]) {
      await aiGenerateStream(messages, scenario: scene, sessionId: _session)
          .last;
      final body = requests.last.body;
      final options = body['generationConfig'] ?? body;
      expect(options[field], 777, reason: scene.name);
      expect(options['temperature'], temperature, reason: scene.name);
      expect(outputModes.last, 'provider');
    }
    for (final limit in [512, 4096]) {
      await aiGenerateStream(messages,
              explicitProvider: chat,
              sessionId: _session,
              maxOutputTokens: limit)
          .last;
      expect(requests.last.body['max_completion_tokens'], limit);
      expect(outputModes.last, 'task');
    }
    generation['maxTokens'] = 999;
    revision++;
    await expectLater(aiGenerateStream(messages, sessionId: _session).last,
        throwsA(anything));
    expect(requests, hasLength(6));
  });

  test(
      'legacy automatic 2048 stays automatic, explicit 2048 and zero temperature survive confirmation',
      () async {
    generation.addAll({'temperature': 0, 'maxTokens': 2048});
    await confirm();
    AiProvider current() =>
        resolveAiProvider(loadAiProviders(), AiScenario.chat)!;
    expect(AiContextWindow.forProvider(current()).replyTokens, 8000);
    generation['maxTokensExplicit'] = true;
    revision++;
    await confirm();
    final provider =
        current().copyWith(reasoningEffort: AiReasoningEffort.auto);
    expect(AiContextWindow.forProvider(provider).replyTokens, 2048);
    await aiGenerateStream(messages,
            explicitProvider: provider, sessionId: _session)
        .last;
    expect(requests.single.body['temperature'], 0);
    expect(requests.single.body['max_completion_tokens'], 2048);
    generation['maxTokens'] = 15000;
    revision++;
    await confirm();
    expect(AiContextWindow.forProvider(current()).replyTokens, 8000);
    expect(CloudAi.generation(provider).output, isNull);
  });

  for (final (scene, model) in [
    (AiScenario.chat, '读书'),
    (AiScenario.inline, 'response'),
    (AiScenario.translate, 'haiku'),
    (AiScenario.ocr, 'gem'),
  ]) {
    test(
        '${_protocols[model]} real SDK sends native JSON and SSE to one authorized library',
        () async {
      await confirm();
      final p = resolveAiProvider(loadAiProviders(), scene)!;
      expect(p.model, model);
      expect(CloudAi.wireProtocol(p.protocol), _protocols[model]);
      final config = LangchainAiConfig.fromCloud(p, sessionId: _session)
          .copyWith(maxTokens: 100);
      expect(config.apiKey, isEmpty);
      final sdk = const LangchainAiRegistry(null)
          .resolveByProtocol(p.protocol, config)
          .model;
      try {
        expect((await sdk.invoke(PromptValue.chat(messages))).output.content,
            'ok');
        // Tool rounds reuse this model instance after consuming an earlier reply.
        for (var turn = 0; turn < 2; turn++) {
          final parts = await sdk.stream(PromptValue.chat(messages)).toList();
          expect(parts.map((part) => part.output.content).join(), 'ok');
        }
      } finally {
        sdk.close();
      }
      expect(
          await aiGenerateStream(messages, scenario: scene, sessionId: _session)
              .last,
          contains('ok'));
      expect(requests.map((r) => r.streaming), [false, true, true, true]);
      expect(requests.map((r) => r.model), everyElement(model));
      expect(requests.last.body['reasoning_effort'],
          scene == AiScenario.chat ? 'high' : null);
    });

    test(
        '${_protocols[model]} close interrupts a request waiting for response headers',
        () async {
      await confirm();
      final p = resolveAiProvider(loadAiProviders(), scene)!;
      final config = LangchainAiConfig.fromCloud(p, sessionId: _session)
          .copyWith(maxTokens: 100);
      final sdk = const LangchainAiRegistry(null)
          .resolveByProtocol(p.protocol, config)
          .model;
      waiting = Completer<void>();
      final result = sdk.stream(PromptValue.chat(messages)).toList();
      final stopped = expectLater(result, throwsA(anything));
      await waiting!.future.timeout(const Duration(seconds: 3));
      sdk.close();
      await stopped.timeout(const Duration(seconds: 3));
      expect(requests, hasLength(1));
    });
  }

  test(
      'read-only catalog and explicit extras are isolated from same-id local credentials',
      () async {
    final prefs = Prefs().prefs;
    final original = prefs.getString('aiProviders');
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final local = container.read(aiProvidersProvider).single;
    expect(local.currentApiKey, 'local-fixture-key');
    AiContextWindow.saveLocalLimit(_id, local.model, 9090);
    automaticAiTitles = true;
    const route = AiRoute(providerId: _id, model: '读书');
    await setAiRoute(AiScenario.followUp, route);
    await SearchAgent.book.select(route);
    await MemoryBackground.configure(route, enabled: true);
    await const CompactionOptions(enabled: true).save();
    await ChatImageTarget(local).allow();
    await confirm();
    final list = container.read(aiProvidersProvider);
    expect(list.length, 2);
    expect(list.expand((p) => p.apiKeys), isEmpty);
    expect(list.first.id, _id);
    expect(list.first.title, 'Library');
    expect(list.last.enabled, isFalse);
    expect(CloudAi.available(local), isFalse);
    expect(CloudAi.available(list.last), isFalse);
    expect(CloudAi.available(list.first), isTrue);
    expect(ChatImageTarget(list.first).needsConsent, isTrue);
    expect(automaticAiTitles, isFalse);
    expect(getAiRoute(AiScenario.followUp), isNull);
    expect(SearchAgent.book.route, isNull);
    expect(MemoryBackground.enabled, isFalse);
    expect(CompactionOptions.read().enabled, isNull);
    expect(AiContextWindow.forProvider(list.first).limit, 32000);
    final target = resolveAiProvider(list, AiScenario.translate)!;
    expect(AiContextWindow.forProvider(target).limit, 12345);
    expect(target.reasoningEffort, AiReasoningEffort.auto);
    expect(resolveAiProvider(list, AiScenario.chat)!.reasoningEffort,
        AiReasoningEffort.high);
    expect(resolveAiProvider(list, AiScenario.title), isNull);
    expect(VisionOcr.configured()!.protocol, AiProtocol.gemini);
    final actions = container.read(aiProvidersProvider.notifier);
    expect(() => actions.deleteProvider(_id), throwsStateError);
    expect(() => actions.addApiKey(_id, 'do-not-save'), throwsStateError);
    expect(() => actions.setSelectedProvider('off'), throwsStateError);
    await setAiRoute(AiScenario.chat, route);
    await setScenarioEffort(AiScenario.chat, AiReasoningEffort.low);
    expect(prefs.containsKey('aiRoute_chat'), isFalse);
    expect(prefs.containsKey('aiEffort_chat'), isFalse);
    expect(prefs.getString('aiProviders'), original);
    expect(prefs.getString('localSyncAccount.cloudServices.v1'),
        isNot(contains('never-persist-fixture')));
    expect(prefs.getString('localSyncAccount.cloudServices.v1'),
        isNot(contains('local-fixture-key')));
    expect(requests, isEmpty);
    await CloudServiceProfile.disable('ai');
    expect(container.read(aiProvidersProvider).single.currentApiKey,
        'local-fixture-key');
    expect(CloudAi.available(list.first), isFalse);
    expect(automaticAiTitles, isTrue);
    expect(MemoryBackground.enabled, isTrue);
    expect(SearchAgent.book.route, route);
    expect(getAiRoute(AiScenario.followUp), route);
    expect(CompactionOptions.read().enabled, isTrue);
    expect(AiContextWindow.forProvider(local).limit, 9090);
    expect(prefs.getString('aiProviders'), original);
  });

  test(
      'queued work, pause, endpoint changes and revoked grants never switch to local',
      () async {
    await confirm();
    final first = resolveAiProvider(loadAiProviders(), AiScenario.chat)!;
    Prefs().saveCloudSyncEnabled(false);
    expect(CloudAi.isVirtual(loadAiProviders().first), isTrue);
    await expectLater(aiGenerateStream(messages).last, throwsA(anything));
    Prefs().saveCloudSyncEnabled(true);
    await expectLater(
        aiGenerateStream(messages, prepareChat: (p, n) async {
          await confirm();
          return messages;
        }).last,
        throwsA(anything));
    expect(CloudAi.available(first), isFalse);
    address = 'http://127.0.0.1:2/changed';
    revision++;
    await expectLater(aiGenerateStream(messages).last, throwsA(anything));
    expect(CloudAi.isVirtual(loadAiProviders().first), isTrue);
    await CloudServiceProfile.disable('ai');
    await expectLater(aiGenerateStream(messages, explicitProvider: first).last,
        throwsA(anything));
    expect(requests, isEmpty);
  });

  test(
      'unrelated updates remain authorized and stale requests never cross libraries',
      () async {
    await confirm();
    final selected = resolveAiProvider(loadAiProviders(), AiScenario.chat)!;
    final oldScope = CloudAi.scope;
    revision++;
    expect(await aiGenerateStream(messages, sessionId: _session).last,
        contains('ok'));
    expect(CloudAi.scope, oldScope);
    await LibraryWorkspace.scheduleCloud({
      'url': 'http://127.0.0.1:${server.port}',
      'libraryId': 'second',
      'generation': 'fresh',
      'deviceId': 'phone',
      'token': 'fixture',
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    expect(CloudAi.active, isFalse);
    await confirm();
    expect(CloudAi.scope, isNot(oldScope));
    expect(CloudAi.available(selected), isFalse);
    await expectLater(
        aiGenerateStream(messages, explicitProvider: selected).last,
        throwsA(anything));
    expect(requests, hasLength(1));
  });

  for (final startedInCloud in [true, false]) {
    test(
        'an authorization switch after saving a question blocks the same ID (cloud=$startedInCloud)',
        () async {
      final root = await Directory.systemTemp.createTemp('reader-cloud-ai-');
      testDocumentsPathOverride = root.path;
      testCacheDirOverride = root;
      final ref = _Ref();
      addTearDown(() async {
        ref.container.dispose();
        testDocumentsPathOverride = null;
        testCacheDirOverride = null;
        await root.delete(recursive: true);
      });
      if (startedInCloud) await confirm();
      await ref.read(aiChatProvider.future);
      final chat = ref.read(aiChatProvider.notifier);
      final route = aiDestination(loadAiProviders(), AiScenario.chat);
      final stream = StreamIterator(chat.sendMessageStream(
          'synthetic-question', ref, false,
          scenario: AiScenario.chat, route: route));
      expect(await stream.moveNext(), isTrue);
      if (startedInCloud) {
        await CloudServiceProfile.disable('ai');
      } else {
        await confirm();
      }
      await expectLater(stream.moveNext(), throwsA(AiFailure.stopped));
      await stream.cancel();
      final entry = (await AiHistoryStore.readHistory()).single;
      expect(entry.interruption, AiFailure.stopped);
      expect(entry.completed, isFalse);
      expect(entry.messages.first.contentAsString, 'synthetic-question');
      expect(requests, isEmpty);
    });
  }

  test('four locales identify paused access and changed cloud destinations',
      () async {
    await confirm();
    final list = loadAiProviders();
    final locales = await Future.wait([
      for (final locale in const [
        Locale('en'),
        Locale('zh'),
        Locale('zh', 'CN'),
        Locale('zh', 'TW')
      ])
        lookupL10n(locale),
    ]);
    Prefs().saveCloudSyncEnabled(false);
    for (final l in locales) {
      expect(aiScenarioIssue(l, list, AiScenario.chat),
          contains(l.cloudServicesFailed));
    }
    Prefs().saveCloudSyncEnabled(true);
    revision++;
    address = 'http://127.0.0.1:2/changed';
    await expectLater(aiGenerateStream(messages).last, throwsA(anything));
    for (final l in locales) {
      expect(aiScenarioIssue(l, list, AiScenario.chat),
          contains(l.cloudServicesChanged));
    }
    expect(requests, isEmpty);
  });

  testWidgets(
      'local provider draft pauses when sync selects a same-id cloud provider',
      (tester) async {
    await tester.pumpWidget(const ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: AiProviderListPage())));
    await tester.pumpAndSettle();
    final l = L10n.of(tester.element(find.byType(AiProviderListPage)));
    await tester.tap(find.text(_local.title));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'My local draft');
    await tester.pumpAndSettle();
    final save = tester
        .widget<TextButton>(find.widgetWithText(TextButton, l.commonSave))
        .onPressed!;
    await tester.runAsync(confirm);
    // The old action may still be dispatched before the first new frame.
    save();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text(l.cloudServicesManaged), findsOneWidget);
    expect(find.byTooltip(l.aiCatalogTest), findsNothing);
    expect(find.text(l.commonSave), findsNothing);
    expect(Prefs().prefs.getString('aiProviders'), jsonEncode([_local]));
    await CloudServiceProfile.disable('ai');
    await tester.pumpAndSettle();
    expect(find.text('My local draft'), findsOneWidget);
    await tester.tap(find.text(l.commonSave));
    await tester.pumpAndSettle();
    expect(loadAiProviders().single.title, 'My local draft');
    expect(loadAiProviders().single.url, _local.url);
    expect(
        loadAiProviders().single.apiKeys.single.key, _local.apiKeys.single.key);
    expect(requests, isEmpty);
  });

  testWidgets('a pending local deletion cannot affect a new cloud provider',
      (tester) async {
    await tester.pumpWidget(const ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: AiProviderListPage())));
    await tester.pumpAndSettle();
    final l = L10n.of(tester.element(find.byType(AiProviderListPage)));
    await tester.longPress(find.text(_local.title));
    await tester.pumpAndSettle();
    await tester.runAsync(confirm);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, l.commonDelete));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Library'), findsOneWidget);
    expect(Prefs().prefs.getString('aiProviders'), jsonEncode([_local]));
    expect(requests, isEmpty);
  });

  testWidgets(
      'cloud list displays the active model and overrides without local editors',
      (tester) async {
    await tester.runAsync(confirm);
    await tester.pumpWidget(const ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: AiProviderListPage())));
    await tester.pumpAndSettle();
    expect(find.text('Library'), findsOneWidget);
    expect(find.byIcon(Icons.add), findsNothing);
    expect(find.byType(Switch), findsNothing);
    await tester.tap(find.text('Library'));
    await tester.pumpAndSettle();
    expect(find.text('anthropic · 12345 tokens'), findsOneWidget);
    expect(find.text('responses · 32000 tokens'), findsOneWidget);
    expect(requests, isEmpty);
  });
}
