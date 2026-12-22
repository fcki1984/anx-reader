import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LocalRef extends Fake implements WidgetRef {
  final container = ProviderContainer();

  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

void main() {
  test(
      'local requests verify compaction retry, pause, pins, recall and restoration',
      () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final directory =
        Directory.systemTemp.createTempSync('anx_compact_request_');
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
    final noteAnswers = [
      'unusable',
      '{"notes":[{"turn":1,"kind":"source","text":"old summary"}]}',
      '{"notes":[{"turn":2,"kind":"decision","text":"a choice"}]}',
    ];
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join())
          as Map<String, dynamic>;
      requests.add(body);
      final isNote = body['model'] == 'summary';
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'status': 'completed',
        'output_text': isNote ? noteAnswers.removeAt(0) : 'all done',
      }));
      await request.response.close();
    });
    final provider = AiProvider(
      id: 'alpha',
      title: 'Local',
      url: 'http://127.0.0.1:${server.port}/v1/responses',
      protocol: AiProtocol.responses,
      model: 'chat',
      models: const ['chat', 'summary'],
      modelContextLimits: const {'chat': 16384, 'summary': 1024},
      apiKeys: const [AiApiKey(id: 'local', key: 'fake')],
    );
    Prefs().saveAiProviders([provider]);
    Prefs().selectedAiService = provider.id;
    Prefs().autoChatTitles = false;
    Prefs().enabledAiToolIds = ['current_time'];
    final ref = _LocalRef();
    addTearDown(ref.container.dispose);
    await ref.read(aiChatProvider.future);
    final chat = ref.read(aiChatProvider.notifier);
    final history = ref.read(aiHistoryProvider.notifier);
    const quote = ChatCitation('Volume one', 'Pinned statement');
    final original = AiChatHistoryEntry(
      id: 'test',
      serviceId: 'alpha',
      model: 'chat',
      createdAt: 1,
      updatedAt: 2,
      completed: true,
      messages: [
        ChatMessage.humanText(
            ChatCitation.attach('Earliest exchange', [quote])),
        ChatMessage.ai('<think>private</think>${"字" * 120}'),
        ChatMessage.human(ChatMessageContent.multiModal([
          ChatMessageContent.text('The greenhouse'),
          ChatMessageContent.image(data: 'anx-img-cache://old-attachment'),
        ])),
        ChatMessage.ai(
            "<tool-step name='notes_search' output='secret tool result'/><reply text='${Uri.encodeComponent('書' * 120)}'/>"),
        ChatMessage.humanText('Recent turn'),
        ChatMessage.ai('A recent answer'),
      ],
    );
    await history.upsert(original);
    chat.loadHistoryEntry(original);
    await ChatPins(original.id).update({quote.id});
    await SessionTools(original.id).setAllOff(true);
    await const CompactionOptions(
      enabled: true,
      recent: 1,
      recall: true,
      trigger: 40,
      release: 30,
      route: AiRoute(providerId: 'alpha', model: 'summary'),
      template: 'COMPACTION ONLY',
    ).save();
    final notes =
        ConversationCompaction(original.id, provider, original.messages);
    expect(notes.canCompact, isTrue);
    final success = await notes.compact(current: () => true);
    expect(success, isTrue,
        reason:
            '${notes.lastFailure} · ${notes.progress.value} · ${requests.length}');
    expect(notes.progress.value, (requests: 3, retries: 1));
    expect(requests, hasLength(3));
    for (final body in requests) {
      expect(body['model'], 'summary');
      expect(body['max_output_tokens'], 256);
      expect(body['tools'], anyOf(isNull, isEmpty));
      expect((body['input'] as List), hasLength(2));
      final payload = jsonEncode(body['input']);
      expect(payload, contains('COMPACTION ONLY'));
      expect(payload, isNot(contains('old-attachment')));
      expect(payload, isNot(contains('private')));
      expect(payload, isNot(contains('secret tool result')));
      expect(payload, isNot(contains('Recent turn')));
      final input =
          (body['input'] as List).map((item) => item['content'] as String);
      expect(
          input.fold<int>(
              0, (sum, item) => sum + 8 + AiContextWindow.estimate(item)),
          lessThanOrEqualTo(768));
    }
    await notes.setPaused(true);
    const route = AiRoute(providerId: 'alpha', model: 'chat');
    Future<void> ask(String message) => chat.startReply(
        chat.sendMessageStream(message, ref, false,
            scenario: AiScenario.chat, route: route, allowCompaction: true),
        route);
    await ask('greenhouse');
    expect(requests, hasLength(4));
    final first = jsonEncode(requests.last['input']);
    expect(requests.last['tools'], anyOf(isNull, isEmpty));
    expect(first, contains('old summary'));
    expect(first, contains('The greenhouse'));
    expect(first, contains('Pinned statement'));
    expect(first, contains('Recent turn'));
    expect(first, isNot(contains('Earliest exchange')));
    expect(first, isNot(contains('secret tool result')));
    expect(first, isNot(contains('old-attachment')));
    final afterReply = ConversationCompaction(
        original.id, provider, history.findById(original.id)!.messages);
    expect(afterReply.recalled.single.turn, 2);
    expect(afterReply.recalled.single.reader, contains('The greenhouse'));
    expect(afterReply.paused, isTrue);
    await afterReply.clear();
    await ask('another question');
    expect(requests, hasLength(5));
    final last = jsonEncode(requests.last['input']);
    expect(last, contains('Earliest exchange'));
    expect(last, contains('Pinned statement'));
    expect(last, isNot(contains('old summary')));
    expect(last, isNot(contains('private')));
    expect(last, isNot(contains('old-attachment')));
    expect(afterReply.recalled, isEmpty);
    expect(history.findById(original.id)!.messages, hasLength(10));
    await expectLater(
        ask('問' * 17000),
        throwsA(isA<AiContextTooLong>()
            .having((error) => error.largest, 'cause', AiContextPart.input)));
    expect(history.findById(original.id)!.messages, hasLength(10));
    expect((await AiHistoryStore.readHistory()).single.messages, hasLength(10));
    expect(ref.read(aiChatProvider).valueOrNull, hasLength(10));
    expect(requests, hasLength(5));

    // The full system prompt is only known at the front of the request queue.
    // Preserve this draft in history without forwarding it on the next send.
    Prefs().aiCustomSystemPrompt = '補' * 17000;
    await expectLater(
        ask('private unsent draft'),
        throwsA(isA<AiContextTooLong>()
            .having((error) => error.largest, 'cause', AiContextPart.tools)));
    expect(requests, hasLength(5));
    expect(history.findById(original.id)!.messages, hasLength(12));
    Prefs().aiCustomSystemPrompt = '';
    await ask('Short retry');
    expect(requests, hasLength(6));
    expect(jsonEncode(requests.last['input']),
        isNot(contains('private unsent draft')));
    final recovered = history.findById(original.id)!;
    expect(recovered.messages, hasLength(14));
    expect(recovered.messages[10].contentAsString, 'private unsent draft');
    expect(
        ConversationCompaction(original.id, provider, recovered.messages)
            .canCompact,
        isTrue);
  });
}
