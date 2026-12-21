import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/page/settings_page/narrate.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:anx_reader/service/tts/online_tts.dart';
import 'package:anx_reader/service/tts/azure_tts_backend.dart';
import 'package:anx_reader/service/tts/openai_tts_backend.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _chat = 'https://reader.test/proxy/v1/chat/completions/?v=2';
const _speech = 'https://reader.test/v1/audio/speech';
const _sample = [73, 68, 51, 4, 0, 0];

class _PendingClient extends http.BaseClient {
  final started = Completer<void>();
  final response = Completer<http.StreamedResponse>();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    started.complete();
    return response.future;
  }

  @override
  void close() {
    response.completeError(http.ClientException('Cancelled'));
  }
}

class _Reader extends Fake implements ActiveReaderBridge {
  @override
  final book = Book.mock();
  int advanced = 0;

  @override
  Future<List<TtsSentence>> ttsCollectDetails({
    int count = 1,
    bool includeCurrent = false,
    int offset = 1,
  }) async =>
      const [TtsSentence(text: 'First sentence')];

  @override
  Future<String> ttsNext() async {
    advanced++;
    return '';
  }

  @override
  void ttsStop() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final provider = OpenAiTtsProvider();

  setUp(() async {
    SharedPreferences.setMockInitialValues({'ttsService': 'openai'});
    await Prefs().initPrefs();
  });

  test('existing Speech settings keep the binary endpoint and defaults',
      () async {
    provider.saveConfig({'key': 'test'});
    final audio = await http.runWithClient(
      () => provider.speak('Hello', null, 1, 1),
      () => MockClient((request) async {
        expect(
            request.url.toString(), 'https://api.openai.com/v1/audio/speech');
        expect(request.headers['Authorization'], 'Bearer test');
        expect(jsonDecode(request.body), {
          'model': 'gpt-4o-mini-tts',
          'voice': 'alloy',
          'input': 'Hello',
          'response_format': 'mp3',
          'speed': 1.0,
        });
        return http.Response.bytes(_sample, 200);
      }),
    );
    expect(audio, _sample);
  });

  test('Speech uses numeric speed and preserves only explicit instructions',
      () async {
    provider.saveConfig({'url': _speech, 'instructions': 'Calm'});
    expect(provider.supportsRate, isTrue);
    for (final rate in [0.0, 0.6, 1.25, 2.0]) {
      await http.runWithClient(
          () => provider.speak('Read', null, rate, 1.8),
          () => MockClient((req) async {
                final body = jsonDecode(req.body);
                expect(body['speed'], rate.clamp(0.25, 2.0));
                expect(body['instructions'], 'Calm');
                expect(body.containsKey('pitch'), isFalse);
                return http.Response.bytes(_sample, 200);
              }));
    }
    expect(provider.voiceDigest('Read', 1, 1.8),
        provider.voiceDigest('Read', 1, 1));
  });

  test('Grok uses Speech with a custom voice and optional authentication',
      () async {
    provider.saveConfig({
      'url': 'https://reader.test/v1/',
      'model': 'grok-voice-latest',
      'voice': 'ara',
    });
    final audio = await http.runWithClient(
      () => provider.speak('你好', null, 0.6, 1),
      () => MockClient((request) async {
        expect(request.url.toString(), _speech);
        expect(request.headers.containsKey('Authorization'), isFalse);
        final body = jsonDecode(utf8.decode(request.bodyBytes));
        expect(body['model'], 'grok-voice-latest');
        expect(body['voice'], 'ara');
        expect(body.containsKey('speed'), isFalse);
        expect(provider.supportsRate, isFalse);
        expect(body['input'], '你好');
        return http.Response.bytes(_sample, 200,
            headers: {'content-type': 'audio/mpeg'});
      }),
    );
    expect(audio, _sample);
  });

  test('Chat requests audio and leaves user text untouched', () async {
    provider.saveConfig({
      'url': _chat,
      'model': 'audio-model',
      'voice': 'saved',
      'instructions': '安静地朗读',
      'key': 'test',
    });
    final audio = await http.runWithClient(
      () => provider.speak('你是谁？', 'preview', 1.25, 1),
      () => MockClient((request) async {
        expect(request.url.toString(), _chat);
        expect(request.headers['Authorization'], 'Bearer test');
        final body = jsonDecode(utf8.decode(request.bodyBytes));
        expect(body['model'], 'audio-model');
        expect(body['stream'], isFalse);
        expect(body['modalities'], ['text', 'audio']);
        expect(body['audio'], {'voice': 'preview', 'format': 'mp3'});
        expect(body['messages'][0]['role'], 'system');
        expect(body['messages'][0]['content'], contains('安静地朗读'));
        expect(body['messages'][0]['content'], isNot(contains('1.25x')));
        expect(body.containsKey('speed'), isFalse);
        expect(provider.supportsRate, isFalse);
        expect(body['messages'][1], {'role': 'user', 'content': '你是谁？'});
        expect(body.containsKey('input'), isFalse);
        return http.Response(
            '{"choices":[{"message":{"audio":{"data":"${base64Encode(_sample)}"}}}]}',
            200);
      }),
    );
    expect(audio, _sample);
    expect(provider.getSelectedVoice(), 'saved');
  });

  test('Chat also accepts inline audio data URIs and audio responses',
      () async {
    provider.saveConfig({'url': _chat});
    for (final response in [
      http.Response(
          '{"choices":[{"message":{"audio":{"data":"data:audio/mpeg;base64,${base64Encode(_sample)}"}}}]}',
          200),
      http.Response.bytes(_sample, 200,
          headers: {'content-type': 'audio/mpeg'}),
      http.Response('{"audio":{"data":"${base64Encode(_sample)}"}}', 200),
    ]) {
      final audio = await http.runWithClient(
        () => provider.speak('Hello', null, 1, 1),
        () => MockClient((_) async => response),
      );
      expect(audio, _sample);
    }
  });

  test('rejects empty or invalid audio and does not expose a server echo',
      () async {
    provider.saveConfig({'url': _chat});
    for (final response in [
      http.Response('{"choices":[{"message":{"content":"text only"}}]}', 200),
      http.Response('{"choices":[{"message":{"audio":{"data":"!"}}}]}', 200),
      http.Response('', 200),
      http.Response('<html>not audio</html>', 200),
      http.Response('private echo', 401),
    ]) {
      await expectLater(
        http.runWithClient(
          () => provider.speak('Hello', null, 1, 1),
          () => MockClient((_) async => response),
        ),
        throwsA(isA<OpenAiTtsException>()
            .having((e) => e.statusCode, 'HTTP error',
                response.statusCode == 401 ? 401 : null)
            .having((e) => e.invalidAudio, 'invalid audio',
                response.statusCode == 200)
            .having(
                (e) => e.toString(), 'log', isNot(contains('private echo')))),
      );
    }
  });

  test('stopping playback cancels an outstanding request without advancing',
      () async {
    provider.saveConfig({'url': _chat});
    final reader = _Reader();
    ActiveReaderRegistry.attach(reader);
    addTearDown(() => ActiveReaderRegistry.detach(reader));
    final tts = OnlineTts();
    addTearDown(tts.dispose);
    await tts.init(() async {}, reader.ttsNext, () async {});
    final client = _PendingClient();
    final playing = http.runWithClient(() => tts.speak(), () => client);
    await client.started.future.timeout(const Duration(seconds: 2));
    await tts.stop().timeout(const Duration(seconds: 2));
    await playing;
    expect(client.response.isCompleted, isTrue);
    expect(reader.advanced, 0);
  });

  for (final endpoint in [_speech, _chat]) {
    test('failure stops at the current sentence for $endpoint', () async {
      provider.saveConfig({'url': endpoint});
      final reader = _Reader();
      ActiveReaderRegistry.attach(reader);
      addTearDown(() => ActiveReaderRegistry.detach(reader));
      final tts = OnlineTts();
      addTearDown(tts.dispose);
      await tts.init(() async {}, reader.ttsNext, () async {});
      var requests = 0;
      await http.runWithClient(
        () => tts.speak().timeout(const Duration(seconds: 2)),
        () => MockClient((_) async {
          requests++;
          return http.Response('{"error":"unsupported model"}', 400);
        }),
      );
      expect(tts.ttsStateNotifier.value, TtsStateEnum.stopped);
      expect(reader.advanced, 0);
      expect(requests, 3);
    });
  }

  test('empty synthesis audio retries and stops before advancing', () async {
    provider.saveConfig({'url': _speech});
    final reader = _Reader();
    ActiveReaderRegistry.attach(reader);
    addTearDown(() => ActiveReaderRegistry.detach(reader));
    final tts = OnlineTts();
    addTearDown(tts.dispose);
    await tts.init(() async {}, reader.ttsNext, () async {});
    var requests = 0;
    await http.runWithClient(
      () => tts.speak().timeout(const Duration(seconds: 2)),
      () => MockClient((_) async {
        requests++;
        return http.Response.bytes([], 200,
            headers: {'content-type': 'audio/mpeg'});
      }),
    );
    expect(tts.ttsStateNotifier.value, TtsStateEnum.stopped);
    expect(reader.advanced, 0);
    expect(requests, 3);
  });

  test('Azure service error retries and stops before advancing', () async {
    SharedPreferences.setMockInitialValues(
        {'ttsService': 'azure', 'localReadingCache.audio': 0});
    await Prefs().initPrefs();
    Prefs().ttsService = 'azure';
    Prefs().setTtsVoiceModel('azure', 'en-US-Test');
    AzureTtsProvider().saveConfig({'key': 'offline-test', 'region': 'westus'});
    final reader = _Reader();
    ActiveReaderRegistry.attach(reader);
    addTearDown(() => ActiveReaderRegistry.detach(reader));
    final tts = OnlineTts();
    addTearDown(tts.dispose);
    expect(tts.backend.service.toString(), 'TtsService.azure');
    await tts.init(() async {}, reader.ttsNext, () async {});
    var requests = 0;
    await http.runWithClient(
      () => tts.speak().timeout(const Duration(seconds: 2)),
      () => MockClient((_) async {
        requests++;
        return http.Response('offline failure', 503);
      }),
    );
    expect(tts.ttsStateNotifier.value, TtsStateEnum.stopped);
    expect(reader.advanced, 0);
    expect(requests, 3);
  });

  testWidgets('custom voice can be tested without loading the OpenAI list',
      (tester) async {
    provider.saveConfig(
        {'url': _speech, 'voice': 'ara', 'model': 'grok-voice-latest'});
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: const Scaffold(body: NarrateSettings()),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Test'), 250,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('Test'), findsOneWidget);
    expect(find.text('ara'), findsOneWidget);
    expect(find.text('grok-voice-latest'), findsOneWidget);
  });
}
