import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/service/ai/ai_failure.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/chat_measurement.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain/langchain.dart';
import 'package:langchain_openai/langchain_openai.dart';

class _Model extends Fake implements BaseChatModel<ChatOpenAIOptions> {
  final output = StreamController<ChatResult>();
  @override
  ChatOpenAIOptions get defaultOptions => const ChatOpenAIOptions();
  @override
  Stream<ChatResult> stream(PromptValue input, {ChatOpenAIOptions? options}) =>
      output.stream;
  @override
  void close() {}
}

class _LocalRef extends Fake implements WidgetRef {
  final container = ProviderContainer();
  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

void main() {
  for (final stop in [false, true]) {
    test(
        'reopen text and provider usage after ${stop ? 'stopping' : 'background completion'}',
        () async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      final root = await Directory.systemTemp.createTemp('reader-chat-');
      testDocumentsPathOverride = root.path;
      testCacheDirOverride = root;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final received = Completer<void>();
      final finish = Completer<void>();
      final ref = _LocalRef();
      addTearDown(() async {
        if (!finish.isCompleted) finish.complete();
        ChatMeasurement.onSample = null;
        ref.container.dispose();
        await server.close(force: true);
        testDocumentsPathOverride = null;
        testCacheDirOverride = null;
        await root.delete(recursive: true);
      });
      var count = 0;
      ChatMeasurement.onSample = (event, {index, length, bytes, micros}) {
        if (event == 'chunk' && ++count == 2) received.complete();
      };
      server.listen((request) async {
        await request.drain<void>();
        final response = request.response
          ..bufferOutput = false
          ..headers.contentType = ContentType('text', 'event-stream');
        void send(String? text) {
          final event = jsonEncode({
            'id': 'offline',
            'object': 'chat.completion.chunk',
            'created': 1,
            'model': 'test',
            'choices': [
              if (text != null)
                {
                  'index': 0,
                  'delta': {'content': text},
                  'finish_reason': null,
                }
            ],
            if (text == null)
              'usage': {
                'prompt_tokens': 10,
                'completion_tokens': 3,
                'total_tokens': 13,
                'prompt_tokens_details': {'cached_tokens': 2}
              }
          });
          response.write('data: $event\n\n');
        }

        send('Start');
        if (stop) send(null);
        send(' of reply');
        await response.flush();
        await finish.future;
        if (!stop) {
          send(' - final');
          send(null);
          response.write('data: [DONE]\n\n');
        }
        await response.close();
      });
      const route = AiRoute(providerId: 'offline', model: 'test');
      Prefs()
        ..saveAiProviders([
          AiProvider(
              id: route.providerId,
              title: 'Offline',
              protocol: AiProtocol.openai,
              model: route.model,
              url: 'http://127.0.0.1:${server.port}/v1',
              apiKeys: const [AiApiKey(id: 'a', key: 'dummy')])
        ])
        ..selectedAiService = route.providerId
        ..enabledAiToolIds = []
        ..autoChatTitles = false;
      await ref.read(aiChatProvider.future);
      final chat = ref.read(aiChatProvider.notifier);
      final job = chat.startReply(
          chat.sendMessageStream('Question', ref, false,
              scenario: AiScenario.chat, route: route),
          route);
      await received.future.timeout(const Duration(seconds: 5));
      if (stop) chat.stopReply();
      chat.clear();
      finish.complete();
      await job.timeout(const Duration(seconds: 5));
      expect(chat.currentSessionId, isNull);
      final saved = (await AiHistoryStore.readHistory()).single;
      expect(saved.completed, !stop);
      expect(saved.interruption, stop ? AiFailure.stopped : null);
      expect(chatAnswerForContext(saved.messages.last.contentAsString),
          contains(stop ? 'Start of reply' : 'Start of reply - final'));
      expect(saved.usageForMessage(1)?.toJson(),
          {'inputTokens': 10, 'outputTokens': 3, 'cacheReadTokens': 2});
      chat.loadHistoryEntry(saved);
      expect(chat.usageForMessage(1)?.outputTokens, 3);
    });
  }

  for (final agent in [false, true]) {
    for (final stopped in [false, true]) {
      test(
          'keep reported usage after ${stopped ? 'cancel' : 'error'}, agent=$agent',
          () async {
        final model = _Model();
        final runner = CancelableLangchainRunner();
        final stream = agent
            ? runner.streamAgent(
                model: model, tools: [], history: [], input: 'test')
            : runner.stream(
                model: model,
                prompt: PromptValue.chat([ChatMessage.humanText('test')]));
        final arrived = Completer<void>();
        final result = stream.listen((_) {
          if (!arrived.isCompleted) arrived.complete();
        }).asFuture<void>();
        for (final n in [2, 3]) {
          model.output.add(ChatResult(
              id: '1',
              output: const AIChatMessage(content: 'done'),
              finishReason: FinishReason.stop,
              metadata: const {'cacheReadTokens': 2},
              usage: LanguageModelUsage(promptTokens: 10, responseTokens: n)));
        }
        await arrived.future.timeout(const Duration(seconds: 5));
        if (stopped) {
          runner.cancel();
          await result;
        } else {
          model.output.addError(StateError('interrupted'));
          await expectLater(result, throwsStateError);
        }
        await model.output.close();
        expect(runner.usage.toJson(),
            {'inputTokens': 10, 'outputTokens': 3, 'cacheReadTokens': 2});
      });
    }
  }
}
