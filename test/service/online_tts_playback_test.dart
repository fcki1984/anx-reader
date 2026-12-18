import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/service/tts/epub_narration.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:anx_reader/service/tts/online_tts.dart';
import 'package:anx_reader/service/tts/openai_tts_backend.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _BookReader extends Fake implements ActiveReaderBridge {
  @override
  final book = Book.mock();
  int index = 0;
  int advances = 0;
  final turn = Completer<void>();
  late final cursor = EpubNarration(
    collect: (count) async => List.generate(
        7, (i) => TtsSentence(text: '${index + i}', cfi: 'p${index + i}')),
    highlight: (cfi, visible) async => index = int.parse(cfi.substring(1)),
  );

  Future<String> start() => cursor.start(() async => '0');

  @override
  Future<String> ttsNext() {
    advances++;
    return cursor.step(1, () async {
      if (index == 6) await turn.future;
      return '${++index}';
    });
  }

  @override
  Future<void> ttsHighlightByLocation(String location) async {
    expect(location, cursor.currentCfi);
  }

  @override
  Future<List<TtsSentence>> ttsCollectDetails({
    int count = 1,
    bool includeCurrent = false,
    int offset = 1,
  }) async =>
      cursor.peek(count, includeCurrent, offset)!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = 'xyz.luan/audioplayers';
  for (final chat in [false, true]) {
    test(
        'OpenAI ${chat ? "Chat" : "Speech"} continues across hidden page turns',
        () async {
      SharedPreferences.setMockInitialValues({
        'ttsService': 'openai',
        'localReadingCache.audio': 0,
      });
      await Prefs().initPrefs();
      OpenAiTtsProvider().saveConfig({
        'url':
            'https://reader.invalid/v1/${chat ? "chat/completions" : "audio/speech"}',
        'voice': 'fixture',
      });
      final reader = _BookReader();
      ActiveReaderRegistry.attach(reader);
      final engine = OnlineTts();
      await engine.init(reader.start, reader.ttsNext, () async => '');
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() async {
        if (!reader.turn.isCompleted) reader.turn.complete();
        await engine.dispose();
        ActiveReaderRegistry.detach(reader);
        reader.cursor.clear();
        debugDefaultTargetPlatformOverride = null;
      });

      // Exercise the real audioplayers Dart side. Only native decoder events
      // and the provider response are simulated.
      final started = <int>[];
      final requested = <int>[];
      late String events;
      late int source;
      final preparing = Completer<void>();
      final prepared = Completer<void>();
      Future<void> emit(String event) => messenger.handlePlatformMessage(
          events,
          const StandardMethodCodec()
              .encodeSuccessEnvelope({'event': 'audio.$event', 'value': true}),
          (_) {});
      for (final suffix in ['.global', '.global/events']) {
        messenger.setMockMethodCallHandler(
            MethodChannel('$channel$suffix'), (_) async => null);
      }
      messenger.setMockMethodCallHandler(const MethodChannel(channel),
          (call) async {
        switch (call.method) {
          case 'create':
            events = '$channel/events/${call.arguments["playerId"]}';
            messenger.setMockMethodCallHandler(
                MethodChannel(events), (_) async => null);
          case 'setSourceBytes':
            source = (call.arguments['bytes'] as Uint8List).first;
            if (source == 10) {
              preparing.complete();
              await prepared.future;
            }
            await emit('onPrepared');
          case 'resume':
            started.add(source);
        }
        return null;
      });

      Future<void> waitFor(bool Function() check) async {
        final end = DateTime.now().add(const Duration(seconds: 3));
        while (!check() && DateTime.now().isBefore(end)) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(check(), isTrue,
            reason: 'played $started, requested $requested');
      }

      await http.runWithClient(() async {
        final playing = engine.speak();
        try {
          for (var i = 0; i < 21; i++) {
            if (i == 10) {
              await preparing.future.timeout(const Duration(seconds: 3));
              await engine.pause();
              prepared.complete();
              await Future<void>.delayed(const Duration(milliseconds: 100));
              expect(started, List.generate(i, (n) => n),
                  reason: 'native preparation must not start a paused clip');
              await engine.resume();
            }
            await waitFor(() => started.length > i);
            expect(started[i], i);
            if (i == 3) {
              await engine.pause();
              await emit('onComplete');
              await Future<void>.delayed(const Duration(milliseconds: 100));
              expect(reader.advances, i,
                  reason: 'late completion advanced the paused reader');
              expect(started.length, i + 1);
              await engine.resume();
              continue;
            }
            await emit('onComplete');
            if (i == 6) {
              await waitFor(() => reader.index == 6);
              await engine.pause();
              final before = requested.length;
              reader.turn.complete();
              await Future<void>.delayed(const Duration(milliseconds: 150));
              expect(requested.length, before,
                  reason: 'prefetched a new page while paused');
              expect(started.length, 7);
              await engine.resume();
            }
          }
          await waitFor(() => started.length == 22);
          expect(started, List.generate(22, (i) => i));
          expect(requested.toSet().length, requested.length);
          expect(requested.length, lessThanOrEqualTo(32));
          await engine.pause();
          await emit('onComplete');
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await engine.stop().timeout(const Duration(seconds: 2));
          expect(reader.advances, 21);
          expect(started.length, 22);
        } finally {
          if (!reader.turn.isCompleted) reader.turn.complete();
          if (!prepared.isCompleted) prepared.complete();
          await engine.stop();
          await playing;
        }
      },
          () => MockClient((req) async {
                final data = jsonDecode(req.body);
                final id = int.parse(
                    chat ? data['messages'].last['content'] : data['input']);
                requested.add(id);
                if (chat) {
                  return http.Response(
                      jsonEncode({
                        'audio': {
                          'data': base64Encode([id])
                        }
                      }),
                      200,
                      headers: {'content-type': 'application/json'});
                }
                return http.Response.bytes([id], 200,
                    headers: {'content-type': 'audio/mpeg'});
              }));
    });
  }
}
