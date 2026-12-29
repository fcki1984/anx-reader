import 'package:anx_reader/service/ai/ai_failure.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/conversation_title.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestRef extends Fake implements WidgetRef {
  _TestRef(this.container);
  final ProviderContainer container;

  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test(
      'interruptions survive reopen and an unavailable old model stays selected',
      () async {
    final directory = Directory.systemTemp.createTempSync('anx_chat_image_');
    testDocumentsPathOverride = '${directory.path}/docs';
    testCacheDirOverride = directory;
    addTearDown(() {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      directory.deleteSync(recursive: true);
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await request.drain<void>();
      request.response.headers.contentType =
          ContentType('text', 'event-stream');
      request.response.write(
          'data: {"type":"response.output_text.delta","delta":"saved phrase"}\n\n');
      await request.response.close();
    });
    final service = AiProvider(
      id: 'alpha',
      title: 'Local',
      url: 'http://127.0.0.1:${server.port}/v1/responses',
      protocol: AiProtocol.responses,
      model: 'first',
      models: const ['first', 'second'],
      apiKeys: const [AiApiKey(id: 'a', key: 'dummy')],
    );
    Prefs().saveAiProviders([service]);
    Prefs().selectedAiService = service.id;
    Prefs().autoChatTitles = false;
    Prefs().enabledAiToolIds = [];
    await const PersonalMemory('1', 'Keep it brief', [], true, null).save();
    final ref = _TestRef(ProviderContainer());
    addTearDown(ref.container.dispose);
    await ref.read(aiChatProvider.future);
    final chat = ref.read(aiChatProvider.notifier);
    const route = AiRoute(providerId: 'alpha', model: 'second');
    final stream = chat.sendMessageStream('Incomplete?', ref, false,
        scenario: AiScenario.chat, route: route);
    await expectLater(chat.startReply(stream, route), throwsA(anything));
    final saved = (await AiHistoryStore.readHistory()).single;
    expect(saved.completed, isFalse);
    expect(saved.interruption, AiFailure.interrupted);
    expect(chatAnswerForContext(saved.messages.last.contentAsString),
        'saved phrase');
    chat.clear();
    Prefs().saveAiProviders([
      service.copyWith(models: const ['first'])
    ]);
    ref.container.invalidate(aiProvidersProvider);
    chat.loadHistoryEntry(saved);
    expect(chat.sessionRoute, route);
    expect(
        resolveAiProvider(ref.read(aiProvidersProvider), AiScenario.chat,
            override: chat.sessionRoute),
        isNull);
  });

  test(
      'text follow-ups and retries never forward earlier images to a new model',
      () async {
    final directory = Directory.systemTemp.createTempSync('anx_chat_image_');
    testDocumentsPathOverride = '${directory.path}/docs';
    testCacheDirOverride = directory;
    addTearDown(() {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      directory.deleteSync(recursive: true);
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Map<String, dynamic>>[];
    server.listen((request) async {
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'status': 'completed',
        'output_text': 'It is a ferry.',
      }));
      await request.response.close();
    });
    final service = AiProvider(
      id: 'alpha',
      title: 'Local',
      url: 'http://127.0.0.1:${server.port}/v1/responses',
      protocol: AiProtocol.responses,
      model: 'first',
      models: const ['first', 'second'],
      apiKeys: const [AiApiKey(id: 'a', key: 'dummy')],
    );
    Prefs().saveAiProviders([service]);
    Prefs().selectedAiService = service.id;
    Prefs().autoChatTitles = false;
    Prefs().enabledAiToolIds = [];
    await const PersonalMemory('1', 'Keep it brief', [], true, null).save();
    final ref = _TestRef(ProviderContainer());
    addTearDown(ref.container.dispose);
    await ref.read(aiChatProvider.future);
    final chat = ref.read(aiChatProvider.notifier);
    final picture = Uint8List.fromList(utf8.encode('private image data'));
    final first = AiRoute(providerId: service.id, model: 'first');
    final second = AiRoute(providerId: service.id, model: 'second');
    await chat
        .sendMessageStream('What is in this picture?', ref, false,
            scenario: AiScenario.chat, route: first, imageBytes: picture)
        .drain<void>();
    final saved = (await AiHistoryStore.readHistory()).single;
    expect(hasChatMessageImages(saved.messages.first), isTrue);
    final title = ConversationTitle.prompt(saved);
    expect(title.any(hasChatMessageImages), isFalse);
    expect(title.last.contentAsString, contains('What is in this picture?'));
    expect(title.last.contentAsString, isNot(contains(base64Encode(picture))));
    final reopened = await AiHistoryStore.hydrateEntry(saved);
    expect(
        extractChatMessageImageBytes(reopened.messages.first).single, picture);
    final oldTurn = reopened.copyWith(messages: [
      reopened.messages.first,
      assistantMessageFromDisplayContent(
          "<tool-step name='notes_search' output='private_note'/><reply text='It is a ferry.'/>")
    ]);
    chat.loadHistoryEntry(oldTurn);
    for (final retry in [false, true]) {
      await chat
          .sendMessageStream('Where is it?', ref, retry,
              scenario: AiScenario.chat, route: second, allowCompaction: true)
          .drain<void>();
      expect(chat.usedMemories, {'1'});
    }
    expect(requests, hasLength(3));
    expect(requests.first['model'], 'first');
    expect(jsonEncode(requests.first), contains(base64Encode(picture)));
    for (final body in requests.skip(1)) {
      expect(body['model'], 'second');
      final payload = jsonEncode(body);
      expect(payload, contains('What is in this picture?'));
      expect(payload, contains('It is a ferry.'));
      expect(payload, isNot(contains('private_note')));
      expect(payload, contains('Where is it?'));
      expect(payload, contains('Keep it brief'));
      expect(payload, isNot(contains('input_image')));
      expect(payload, isNot(contains('anx-img-cache')));
      expect(payload, isNot(contains(base64Encode(picture))));
    }
    final history = await AiHistoryStore.hydrateEntry(
        (await AiHistoryStore.readHistory()).single);
    expect(
        extractChatMessageImageBytes(history.messages.first).single, picture);
  });

  test('history reflects the new service and retains the original title',
      () async {
    final directory = Directory.systemTemp.createTempSync('anx_chat_route_');
    testDocumentsPathOverride = '${directory.path}/docs';
    testCacheDirOverride = directory;
    addTearDown(() {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      directory.deleteSync(recursive: true);
    });
    final ref = _TestRef(ProviderContainer());
    addTearDown(ref.container.dispose);
    await ref.read(aiChatProvider.future);
    final chat = ref.read(aiChatProvider.notifier);
    final history = ref.read(aiHistoryProvider.notifier);
    const original = AiChatHistoryEntry(
      id: 'old',
      serviceId: 'alpha',
      model: 'text',
      createdAt: 1,
      updatedAt: 2,
      completed: true,
      messages: [],
      customTitle: 'My title',
    );
    await history.upsert(original);
    chat.selectSessionRoute(AiRoute(providerId: 'beta', model: 'text'));
    chat.loadHistoryEntry(original);
    expect(chat.sessionRoute, isNull);
    // The first event is the saved draft, before generation starts.
    await chat
        .sendMessageStream(
          'question',
          ref,
          false,
          scenario: AiScenario.chat,
          route: AiRoute(providerId: 'beta', model: 'other'),
        )
        .first;
    final entry = (await AiHistoryStore.readHistory()).single;
    expect(entry.serviceId, 'beta');
    expect(entry.model, 'other');
    expect(entry.createdAt, 1);
    expect(entry.customTitle, 'My title');
  });
}
