import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show audioHandler;
import 'package:anx_reader/page/book_player/pdf/pdf_bottom_panels.dart';
import 'package:anx_reader/page/settings_page/narrate.dart';
import 'package:anx_reader/widgets/reading_page/tts_widget.dart';
import 'package:anx_reader/widgets/reading_page/tts_fab.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_annotation_manager.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_tts_adapter.dart';
import 'package:anx_reader/service/tts/azure_tts_backend.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:anx_reader/service/tts/narration.dart';
import 'package:anx_reader/service/tts/online_tts.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:anx_reader/service/tts/openai_tts_backend.dart';
import 'package:anx_reader/service/tts/system_tts.dart';
import 'package:anx_reader/service/tts/tts_factory.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Book {
  _Book({this.index = 4, List<String>? lines, this.positions = true})
      : lines = lines ?? List.generate(9, (i) => '${1 + i ~/ 3}-${1 + i % 3}');
  int index;
  final List<String> lines;
  final bool positions;
  int starts = 0, clears = 0;
  String? highlight;
  Completer<void>? turn;

  Future<String> seek(int target) async {
    if (target < 0 || target >= lines.length) return '';
    highlight = 'cfi-$target';
    index = target;
    return lines[target];
  }

  late final reader = Narration(
    owner: this,
    book: Book.mock(),
    chapter: () => 'Chapter ${index ~/ 3 + 1}',
    locate: () {
      starts++;
      return seek(index);
    },
    next: () => seek(index + 1),
    previous: () => seek(index - 1),
    nextSection: () async {
      final result = await seek((index ~/ 3 + 1) * 3);
      await turn?.future;
      return result;
    },
    previousSection: () => seek((index ~/ 3 - 1) * 3),
    collect: (count) async => lines
        .skip(index)
        .take(count)
        .indexed
        .map((entry) => TtsSentence(
            text: entry.$2, cfi: positions ? 'cfi-${index + entry.$1}' : null))
        .toList(),
    highlight: (location) async {
      if (location != 'cfi-$index')
        throw StateError('stale highlight $location');
      highlight = location;
    },
    clear: () {
      clears++;
      highlight = null;
    },
  );
}

class _Pdf extends Fake implements PdfDocument {
  @override
  final pages = <PdfPage>[_Page()];
}

class _TwoPagePdf extends Fake implements PdfDocument {
  @override
  final pages = <PdfPage>[_Page(), _Page()];
}

class _Page extends Fake implements PdfPage {}

class _Annotations extends PdfAnnotationManager {
  PdfSelectionAnchor? mark;
  String fullText = '好的。好的。再见。';
  @override
  void setTtsHighlight(PdfSelectionAnchor? anchor) => mark = anchor;
  @override
  Future<PdfPageText> loadPageStructuredText(int pageNumber) async =>
      PdfPageText(
        pageNumber: 1,
        fullText: fullText,
        charRects:
            List.generate(9, (i) => PdfRect(i.toDouble(), 90, i + 1.0, 80)),
        fragments: const [],
      );
}

/// Real FlutterTts and audioplayers Dart code. Only native completion and the
/// HTTP peer are simulated. Record the text at actual speak/resume, separately
/// from the producer's network requests.
class _Audio {
  final spoken = <String>[];
  final voices = <String>[];
  final requests = <({String service, String text, String voice})>[];
  final focus = <bool>[];
  final players = <String, int>{};
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  static const channel = 'xyz.luan/audioplayers';
  String? player;
  int nativeCommands = 0;
  Completer<int>? utterance;
  Completer<void>? stopping;
  Completer<void>? hold;
  String? heldText;
  bool fail = false;

  void install() {
    messenger.setMockMethodCallHandler(const MethodChannel('flutter_tts'),
        (call) async {
      switch (call.method) {
        case 'getVoices':
          return [
            for (final name in ['saved', 'other'])
              {'name': name, 'locale': 'en'}
          ];
        case 'setVoice':
          voices.add(call.arguments['name'] as String);
        case 'clearVoice':
          voices.add('default');
        case 'speak':
          final args = call.arguments;
          spoken.add(args is Map ? args['text'] as String : args as String);
          utterance = Completer<int>();
          return utterance!.future;
        case 'stop':
          final old = utterance;
          if (old != null && !old.isCompleted) old.complete(0);
          final block = stopping;
          stopping = null;
          if (block != null) await block.future;
      }
      return 1;
    });
    for (final suffix in ['.global', '.global/events']) {
      messenger.setMockMethodCallHandler(
          MethodChannel('$channel$suffix'), (_) async => null);
    }
    messenger.setMockMethodCallHandler(const MethodChannel(channel),
        (call) async {
      nativeCommands++;
      final id = call.arguments['playerId'] as String;
      switch (call.method) {
        case 'create':
          messenger.setMockMethodCallHandler(
              MethodChannel('$channel/events/$id'), (_) async => null);
        case 'setSourceBytes':
          players[id] = (call.arguments['bytes'] as Uint8List).first;
          await emit('onPrepared', id);
        case 'resume':
          player = id;
          final request = requests[players[id]!];
          spoken.add('${request.service}:${request.text}');
      }
      return null;
    });
  }

  Future<void> emit(String event, [String? id]) =>
      messenger.handlePlatformMessage(
          '$channel/events/${id ?? player}',
          const StandardMethodCodec()
              .encodeSuccessEnvelope({'event': 'audio.$event', 'value': true}),
          (_) {});

  Future<http.Response> respond(http.Request request) async {
    final azure = request.url.host.endsWith('speech.microsoft.com');
    final json = azure ? null : jsonDecode(request.body);
    final text = azure
        ? RegExp(r'<prosody[^>]*>\s*([^<]+)')
            .firstMatch(request.body)!
            .group(1)!
            .trim()
        : json['input'] as String;
    final id = requests.length;
    final voice = azure
        ? RegExp("name='([^']+)'").firstMatch(request.body)!.group(1)!
        : json['voice'] as String;
    requests
        .add((service: azure ? 'azure' : 'openai', text: text, voice: voice));
    if (heldText == '*' || text == heldText && !azure) await hold?.future;
    if (fail) return http.Response('error', 400);
    return http.Response.bytes([id], 200,
        headers: {'content-type': 'audio/mpeg'});
  }

  Future<void> wait(bool Function() check) async {
    for (int i = 0; i < 250 && !check(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 4));
    }
    expect(check(), isTrue,
        reason: 'played $spoken, requests $requests, focus $focus');
  }
}

Widget _app(Widget child) => MaterialApp(
      locale: const Locale('en'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: Scaffold(body: child),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Audio audio;
  late TtsHandler handler;
  late SystemTts system;
  late _Book book;
  var now = DateTime.utc(2026, 1, 1);

  setUp(() async {
    SharedPreferences.setMockInitialValues(
        {'ttsService': 'system', 'localReadingCache.audio': 0});
    await Prefs().initPrefs();
    Prefs().setTtsVoiceModel('system', 'saved');
    Prefs().setTtsVoiceModel('azure', 'test-azure');
    AzureTtsProvider().saveConfig({'key': 'offline', 'region': 'eastus'});
    OpenAiTtsProvider().saveConfig({
      'url': 'https://offline.invalid/v1/audio/speech',
      'voice': 'saved-online'
    });
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(TtsFactory().current, isA<SystemTts>());
    audio = _Audio()..install();
    system = SystemTts.androidForTesting();
    book = _Book();
    handler = TtsHandler.forTesting(
      currentEngine: () {
        final engine = TtsFactory().current;
        return engine is SystemTts ? system : engine;
      },
      activate: (active) async {
        audio.focus.add(active);
        return true;
      },
      now: () => now,
    );
  });

  tearDown(() async {
    if (audio.hold case final hold? when !hold.isCompleted) hold.complete();
    await handler.stop();
    handler.timer.dispose();
    debugDefaultTargetPlatformOverride = null;
  });

  Future<void> offline(Future<void> Function() body) =>
      http.runWithClient(body, () => MockClient(audio.respond));

  void advance(int minutes) {
    now = now.add(Duration(minutes: minutes));
    handler.timer.refresh();
  }

  test(
      'system arrows deliver one position, preserve boundaries and ignore panel rebuilds',
      () async {
    unawaited(handler.open(book.reader));
    await audio.wait(() => audio.spoken.isNotEmpty);
    handler.timer.setMinutes(20);
    await handler.open(book.reader);
    expect(audio.spoken, ['2-2']);
    unawaited(handler.playNextSection());
    await audio.wait(() => audio.spoken.length == 2);
    expect(book.highlight, 'cfi-6');
    await handler.playNextSection();
    expect(handler.isPlaying, isFalse);
    expect(book.highlight, 'cfi-6');
    unawaited(handler.playPreviousSection());
    await audio.wait(() => audio.spoken.length == 3);
    unawaited(handler.skipToPrevious());
    await audio.wait(() => audio.spoken.length == 4);
    unawaited(handler.skipToNext());
    await audio.wait(() => audio.spoken.length == 5);
    expect(audio.spoken, ['2-2', '3-1', '2-1', '1-3', '2-1']);
    expect(book.highlight, 'cfi-3');
    expect(handler.timer.value, 20);
    expect(book.starts, 1);
    await handler.pause();
    advance(5);
    await handler.open(book.reader);
    expect(handler.timer.value, 15);
    expect(audio.spoken.length, 5);
    expect(handler.playbackState.value.playing, isFalse);
    handler.timer.setMinutes(30);
    advance(16);
    expect(handler.timer.value, 14);
    handler.timer.setMinutes(0);
    advance(30);
    expect(book.clears, 0);
    handler.timer.setMinutes(2);
    unawaited(handler.play());
    await audio.wait(() => audio.spoken.length == 6);
    final turn = book.turn = Completer<void>();
    final moving = handler.playNextSection();
    await audio.wait(() => book.index == 6);
    advance(2);
    turn.complete();
    await moving;
    await handler.open(book.reader);
    expect(audio.spoken.length, 6);
    expect(book.highlight, isNull);
    expect(handler.timer.value, 0);
    expect(
        handler.playbackState.value.processingState, AudioProcessingState.idle);
    expect(audio.focus.last, isFalse);
  });

  test(
      'settings sample without book, while paused, and over the deadline restores saved voice',
      () async {
    await handler.preview('   ', 'other');
    expect(audio.focus, isEmpty);
    final independent = handler.preview('sample', 'other');
    await audio.wait(() => audio.spoken.length == 1);
    audio.utterance!.complete(1);
    await independent;
    expect(audio.focus, [true, false]);
    unawaited(handler.open(book.reader));
    await audio.wait(() => audio.spoken.length == 2);
    final sample = handler.preview('test only', 'other');
    await audio.wait(() => audio.spoken.length == 3);
    expect(handler.ttsStateNotifier.value, TtsStateEnum.paused);
    audio.utterance!.complete(1);
    await sample;
    expect(book.highlight, 'cfi-4');
    expect(handler.playbackState.value.playing, isFalse);
    unawaited(handler.play());
    await audio.wait(() => audio.spoken.length == 4);
    await handler.pause();
    handler.timer.setMinutes(1);
    final last = handler.preview('default', null);
    await audio.wait(() => audio.spoken.length == 5);
    advance(1);
    expect(audio.utterance!.isCompleted, isFalse);
    expect(handler.timer.value, 0);
    expect(handler.isPlaying, isFalse);
    expect(audio.focus.last, isTrue);
    audio.utterance!.complete(1);
    await last;
    expect(audio.spoken, ['sample', '2-2', 'test only', '2-2', 'default']);
    expect(audio.voices, ['other', 'saved', 'other', 'saved', 'saved']);
    expect(Prefs().getTtsVoiceModel('system'), 'saved');
    expect(book.starts, 1);
    expect(audio.focus.last, isFalse);
  });

  test(
      'stale close, stop completion, old callback and deadline cannot touch the new reader',
      () async {
    unawaited(handler.open(book.reader));
    await audio.wait(() => audio.spoken.isNotEmpty);
    handler.timer.setMinutes(10);
    final ended = handler.tts.onEnded!;
    advance(2);
    final block = audio.stopping = Completer<void>();
    final closing = handler.close(book);
    final reopened = _Book(index: 2);
    unawaited(handler.open(reopened.reader));
    await audio.wait(() => audio.spoken.length == 2);
    handler.timer.setMinutes(20);
    block.complete();
    await closing;
    await handler.close(Object());
    await handler.close(book);
    ended();
    advance(9);
    expect(handler.timer.value, 11);
    expect(reopened.highlight, 'cfi-2');
    expect(reopened.clears, 0);
    expect(handler.playbackState.value.playing, isTrue);
    expect(audio.focus.last, isTrue);
    expect(book.clears, 1);
    await handler.close(reopened);
    expect(audio.focus.last, isFalse);
    expect(handler.timer.value, 0);
    expect(reopened.clears, 1);
  });

  test(
      'switch system, online, online, system with stale synthesis and audibly independent samples',
      () => offline(() async {
            final state = handler.ttsStateNotifier;
            unawaited(handler.open(book.reader));
            await audio.wait(() => audio.spoken.length == 1);
            handler.timer.setMinutes(20);
            await handler.switchTtsType('openai');
            expect(state.value, TtsStateEnum.paused);
            expect(handler.playbackState.value.playing, isFalse);
            await handler.open(book.reader);
            expect(audio.requests, isEmpty);
            audio.heldText = '2-2';
            final hold = audio.hold = Completer<void>();
            unawaited(handler.play());
            await audio.wait(() => audio.requests.isNotEmpty);
            await handler.switchTtsType('azure');
            expect(handler.isPlaying, isFalse);
            unawaited(handler.play());
            await audio.wait(() => audio.spoken.length == 2);
            expect(audio.spoken.last, 'azure:2-2');
            expect(audio.requests.last.voice, 'test-azure');
            hold.complete();
            await pumpEventQueue();
            expect(audio.spoken, ['2-2', 'azure:2-2']);
            expect(handler.playbackState.value.playing, isTrue);
            expect(identical(state, handler.ttsStateNotifier), isTrue);
            await handler.pause();
            await handler.switchTtsType('openai');
            final previous = audio.requests.length;
            final sample = handler.preview('test sentence', 'alternate');
            await audio.wait(() => audio.spoken.length == 3);
            expect(audio.requests.skip(previous).single,
                (service: 'openai', text: 'test sentence', voice: 'alternate'));
            await audio.emit('onComplete');
            await sample;
            expect(OpenAiTtsProvider().getSelectedVoice(), 'saved-online');
            expect(state.value, TtsStateEnum.paused);
            expect(audio.focus.last, isFalse);
            unawaited(handler.play());
            await audio.wait(() => audio.spoken.length == 4);
            expect(audio.spoken.last, 'openai:2-2');
            unawaited(handler.playNextSection());
            await audio.wait(() => audio.spoken.length == 5);
            expect(audio.spoken.last, 'openai:3-1');
            expect(book.highlight, 'cfi-6');
            unawaited(handler.playPreviousSection());
            await audio.wait(() => audio.spoken.length == 6);
            expect(audio.spoken.last, 'openai:2-1');
            unawaited(handler.skipToPrevious());
            await audio.wait(() => audio.spoken.length == 7);
            expect(audio.spoken.last, 'openai:1-3');
            await handler.switchTtsType('system');
            expect(handler.playbackState.value.playing, isFalse);
            advance(5);
            expect(handler.timer.value, 15);
            unawaited(handler.play());
            await audio.wait(() => audio.spoken.length == 8);
            expect(audio.spoken.last, '1-3');
            expect(book.starts, 1);
            await handler.stop();
            expect(handler.timer.value, 0);
            expect(audio.focus.last, isFalse);
          }));

  test(
      'service preference sync is deferred until the next session in either direction',
      () => offline(() async {
            final saved = handler.ttsStateNotifier;
            Future<void> sync(String service) => Prefs().applyPrefsBackupMap({
                  'ttsService': {'type': 'string', 'value': service}
                });
            for (final service in ['openai', 'azure', 'system']) {
              final previous = Prefs().ttsService;
              final count = audio.spoken.length;
              unawaited(handler.open(book.reader, restart: true));
              await audio.wait(() => audio.spoken.length > count);
              final active = handler.tts;
              final requests = audio.requests.length;
              await sync(service);
              expect(Prefs().ttsService, service);
              expect(TtsFactory().current == active, isFalse);
              expect(handler.tts, same(active));
              expect(handler.isPlaying, isTrue);
              expect(audio.requests.length, requests);
              expect(handler.ttsStateNotifier, same(saved));
              unawaited(handler.playNext());
              await audio.wait(() => audio.spoken.length > count + 1);
              expect(
                  audio.spoken.last,
                  previous == 'system'
                      ? book.lines[book.index]
                      : '$previous:${book.lines[book.index]}');
              await handler.stop();
              unawaited(handler.play());
              await audio.wait(() => audio.spoken.length > count + 2);
              expect(
                  audio.spoken.last,
                  service == 'system'
                      ? book.lines[book.index]
                      : '$service:${book.lines[book.index]}');
              await handler.stop();
            }
          }));

  test(
      'a change of credentials invalidates outstanding speech and holds the cursor',
      () => offline(() async {
            await handler.switchTtsType('openai');
            audio.heldText = '*';
            audio.hold = Completer<void>();
            final playing = handler.open(book.reader);
            await audio.wait(() => audio.requests.length == 5);
            OpenAiTtsProvider().saveConfig({
              ...OpenAiTtsProvider().getConfig(),
              'key': 'new-local-key',
            });
            audio.hold!.complete();
            await playing;
            expect(audio.requests.length, 5);
            expect(audio.spoken, isEmpty);
            expect(handler.isPlaying, isFalse);
            expect(book.highlight, 'cfi-4');
            unawaited(handler.play());
            await audio.wait(() => audio.spoken.isNotEmpty);
            expect(audio.spoken.single, 'openai:2-2');
          }));

  test(
      'successive skips synthesize only their targets, then resume lookahead',
      () => offline(() async {
            await handler.switchTtsType('openai');
            book = _Book(index: 0);
            unawaited(handler.open(book.reader));
            await audio.wait(() => audio.spoken.isNotEmpty);
            expect(audio.requests.length, 5);
            for (var i = 1; i < 4; i++) {
              unawaited(handler.playNext());
              await audio.wait(() => audio.spoken.length == i + 1);
              expect(audio.requests.length, 5 + i);
              expect(audio.requests.last.text, book.lines[i]);
            }
            await audio.emit('onComplete');
            await audio.wait(() => audio.spoken.length == 5);
            expect(audio.requests.length, 13);
            expect(audio.spoken.last, 'openai:2-2');
          }));

  for (final positions in [true, false]) {
    test(
        'overlapping lookahead, equal short sentences and backward replay, positions=$positions',
        () => offline(() async {
              await handler.switchTtsType('openai');
              final lines =
                  List.generate(110, (i) => i % 3 == 2 ? 'line $i' : '好的');
              book = _Book(index: 0, positions: positions, lines: lines);
              final playing = handler.open(book.reader);
              final engine = handler.tts as OnlineTts;
              for (int i = 0; i < lines.length; i++) {
                await audio.wait(() => audio.spoken.length > i);
                expect(audio.spoken[i], 'openai:${lines[i]}');
                expect(book.highlight, 'cfi-$i');
                expect(engine.bufferedCount, lessThanOrEqualTo(5));
                await audio.emit('onComplete');
              }
              await playing;
              await pumpEventQueue();
              expect(audio.requests.map((r) => r.text), lines);
              expect(audio.spoken.length, 110);
              expect(engine.bufferedCount, 0);
              expect(handler.isPlaying, isFalse);
              expect(book.highlight, isNull);
              expect(audio.focus, [true, false]);
              book.index = 5;
              unawaited(handler.play());
              await audio.wait(() => audio.spoken.length == 111);
              unawaited(handler.playPrevious());
              await audio.wait(() => audio.spoken.length == 112);
              expect(audio.spoken.last, 'openai:好的');
              expect(book.index, 4);
            }));
  }

  test(
      'one sample wins, failed sample never starts the book, book failure returns focus',
      () => offline(() async {
            await handler.switchTtsType('openai');
            audio.heldText = 'old';
            final block = audio.hold = Completer<void>();
            final old = handler.preview('old', 'other');
            await audio.wait(() => audio.requests.isNotEmpty);
            final latest = handler.preview('new', null);
            await audio.wait(() => audio.spoken.isNotEmpty);
            block.complete();
            await old;
            expect(audio.spoken, ['openai:new']);
            expect(audio.focus, [true]);
            await audio.emit('onComplete');
            await latest;
            expect(audio.focus, [true, false]);
            unawaited(handler.open(book.reader));
            await audio.wait(() => audio.spoken.length == 2);
            audio.fail = true;
            await expectLater(handler.preview('error', null),
                throwsA(isA<OpenAiTtsException>()));
            expect(handler.ttsStateNotifier.value, TtsStateEnum.paused);
            expect(book.highlight, 'cfi-4');
            expect(audio.focus.last, isFalse);
            await handler.play();
            await pumpEventQueue();
            expect(audio.focus.last, isFalse);
            expect(handler.isPlaying, isFalse);
            expect(book.highlight, 'cfi-4');
            audio.fail = false;
            unawaited(handler.play());
            await audio.wait(() => audio.spoken.length == 3);
            expect(audio.spoken.last, 'openai:2-2');
            expect(book.starts, 1);
          }));

  test(
      'PDF identical selections and EPUB route handoff keep separate highlights',
      () => offline(() async {
            final doc = _Pdf();
            final marks = _Annotations();
            addTearDown(marks.dispose);
            final adapter = PdfTtsAdapter(
              annotationManager: marks,
              getDocument: () => doc,
              getCurrentPage: () => 1,
              onGoToPage: (_) async {},
              onEnsureRectVisible: (_, __) async {},
            );
            final pdf = Narration(
                owner: adapter,
                book: Book.mock()..filePath = 'fixture.pdf',
                chapter: () => 'PDF',
                locate: adapter.init,
                next: adapter.next,
                previous: adapter.prev,
                collect: (n) =>
                    adapter.collectDetails(count: n, includeCurrent: true),
                highlight: adapter.highlightByLocation,
                clear: adapter.stop);
            unawaited(handler.open(pdf));
            await audio.wait(() => audio.spoken.length == 1);
            expect(marks.mark?.startOffset, 0);
            expect((await pdf.collect(2)).map((s) => s.cfi).toSet().length, 2);
            await handler.switchTtsType('openai');
            unawaited(handler.play());
            await audio.wait(() => audio.spoken.length == 2);
            expect(marks.mark?.startOffset, 0);
            await audio.emit('onComplete');
            await audio.wait(() => audio.spoken.length == 3);
            expect(marks.mark?.startOffset, 3);
            expect(audio.spoken, ['好的。', 'openai:好的。', 'openai:好的。']);
            unawaited(handler.open(book.reader));
            await audio.wait(() => audio.spoken.length == 4);
            await handler.close(adapter);
            expect(marks.mark, isNull);
            expect(book.highlight, 'cfi-4');
            unawaited(handler.open(pdf));
            await audio.wait(() => audio.spoken.length == 5);
            await handler.close(book);
            expect(marks.mark?.startOffset, 0);
            expect(book.highlight, isNull);
            expect(handler.isPlaying, isTrue);
          }));

  for (final sample in [
    (
      label: 'prefers corrected OCR and joins soft lines',
      corrected: true,
      rows: ['校正页软换行', '接续同一句。第二句。'],
      want: ['校正页软换行 接续同一句。', '第二句。']
    ),
    (
      label: 'reads whole cached OCR paragraphs on a scanned page',
      corrected: false,
      rows: ['段落一', '', '段落二'],
      want: ['段落一', '段落二']
    ),
    (
      label: 'keeps separate table rows with blank boundaries',
      corrected: false,
      rows: ['表头 A', '表头 B', '', '甲', '乙'],
      want: ['表头 A 表头 B', '甲 乙']
    ),
  ]) {
    test(
        'PDF narration ${sample.label}',
        () => offline(() async {
              await handler.switchTtsType('openai');
              final doc = _Pdf();
              final marks = _Annotations()
                ..fullText = sample.corrected
                    ? 'Native text should lose. Native next.'
                    : '';
              addTearDown(marks.dispose);
              final adapter = PdfTtsAdapter(
                annotationManager: marks,
                getDocument: () => doc,
                getCurrentPage: () => 1,
                onGoToPage: (_) async {},
                onEnsureRectVisible: (_, __) async {},
                loadOcrPage: (_) async => OcrPage(
                  corrected: sample.corrected,
                  lines: [
                    for (final row in sample.rows)
                      OcrLine(text: row, box: const Rect.fromLTWH(0, 0, 1, .1))
                  ],
                ),
              );
              final pdf = Narration(
                owner: adapter,
                book: Book.mock()..filePath = 'fixture.pdf',
                chapter: () => 'PDF',
                locate: adapter.init,
                next: adapter.next,
                previous: adapter.prev,
                collect: (n) => adapter.collectDetails(
                  count: n,
                  includeCurrent: true,
                ),
                highlight: adapter.highlightByLocation,
                clear: adapter.stop,
              );
              unawaited(handler.open(pdf));
              await audio
                  .wait(() => audio.requests.length >= sample.want.length);
              expect(
                  audio.requests.map((request) => request.text), sample.want);
              expect(marks.mark, isNull,
                  reason:
                      'OCR line boxes do not support character-accurate highlight');
              await handler.close(adapter);
            }));
  }
  test(
      'PDF narration uses native text before cached OCR and ignores partial OCR',
      () async {
    final doc = _Pdf();
    final marks = _Annotations()..fullText = 'Native sentence.';
    addTearDown(marks.dispose);
    var ocrReads = 0;
    final nativeFirst = PdfTtsAdapter(
      annotationManager: marks,
      getDocument: () => doc,
      getCurrentPage: () => 1,
      onGoToPage: (_) async {},
      onEnsureRectVisible: (_, __) async {},
      loadOcrPage: (_) async {
        ocrReads++;
        return OcrPage(
          corrected: false,
          lines: const [OcrLine(text: 'Cached OCR sentence.', box: Rect.zero)],
        );
      },
    );
    expect(await nativeFirst.init(), 'Native sentence.');
    expect(ocrReads, 1);

    final blankCorrection = PdfTtsAdapter(
      annotationManager: marks,
      getDocument: () => doc,
      getCurrentPage: () => 1,
      onGoToPage: (_) async {},
      onEnsureRectVisible: (_, __) async {},
      loadOcrPage: (_) async => OcrPage(
        corrected: true,
        lines: const [OcrLine(text: '   ', box: Rect.zero)],
      ),
    );
    expect(await blankCorrection.init(), 'Native sentence.');

    marks.fullText = '';
    final scanned = PdfTtsAdapter(
      annotationManager: marks,
      getDocument: () => doc,
      getCurrentPage: () => 1,
      onGoToPage: (_) async {},
      onEnsureRectVisible: (_, __) async {},
      loadOcrPage: (_) async => OcrPage(
        corrected: false,
        partial: true,
        lines: const [
          OcrLine(text: 'Area OCR must not be read.', box: Rect.zero)
        ],
      ),
    );
    expect(await scanned.init(), '',
        reason: 'partial OCR is a region result, not a complete page');
  });

  for (final skipFirst in [false, true]) {
    test(
        'PDF cached OCR follows actual playback after a blank page: $skipFirst',
        () => offline(() async {
              await handler.switchTtsType('openai');
              final doc = _TwoPagePdf();
              final marks = _Annotations()..fullText = '';
              addTearDown(marks.dispose);
              var visible = 1;
              final turns = <int>[];
              late PdfTtsAdapter adapter;
              adapter = PdfTtsAdapter(
                annotationManager: marks,
                getDocument: () => doc,
                getCurrentPage: () => visible,
                onGoToPage: (page) async {
                  visible = page;
                  turns.add(page);
                  expect(
                      adapter.onReaderPageChanged(page,
                          actualPageNumber: visible),
                      isFalse);
                },
                onEnsureRectVisible: (_, __) async =>
                    fail('no native OCR coordinates'),
                loadOcrPage: (page) async => page == 1 && skipFirst
                    ? null
                    : OcrPage(
                        corrected: page == 2,
                        lines: [OcrLine(text: 'Page $page.', box: Rect.zero)],
                      ),
              );
              unawaited(handler.open(Narration(
                owner: adapter,
                book: Book.mock()..filePath = 'fixture.pdf',
                chapter: () => 'PDF',
                locate: adapter.init,
                next: adapter.next,
                previous: adapter.prev,
                collect: (n) =>
                    adapter.collectDetails(count: n, includeCurrent: true),
                highlight: adapter.highlightByLocation,
                clear: adapter.stop,
              )));
              await audio.wait(() => audio.spoken.isNotEmpty);
              if (!skipFirst) {
                expect(visible, 1, reason: 'prefetch must not navigate');
                expect(audio.spoken, ['openai:Page 1.']);
                await audio.emit('onComplete');
                await audio.wait(() => audio.spoken.length == 2);
              }
              expect(audio.spoken.last, 'openai:Page 2.');
              expect(visible, 2);
              expect(turns, [2]);
              expect(marks.mark, isNull);
              await handler.close(adapter);
            }));
  }

  test(
      'manual page turn stops cached audio, while TTS page advance does not',
      () => offline(() async {
            await handler.switchTtsType('openai');
            final doc = _TwoPagePdf();
            final marks = _Annotations();
            addTearDown(marks.dispose);
            var actualPage = 1;
            int? pendingPageEvent;
            late PdfTtsAdapter adapter;
            adapter = PdfTtsAdapter(
              annotationManager: marks,
              getDocument: () => doc,
              getCurrentPage: () => actualPage,
              onGoToPage: (page) async {
                actualPage = page;
                pendingPageEvent = page;
              },
              onEnsureRectVisible: (_, __) async {},
            );
            expect(await adapter.init(), '好的。');
            expect(await adapter.nextSection(), '好的。');
            expect(pendingPageEvent, 2);
            expect(
              adapter.onReaderPageChanged(
                pendingPageEvent!,
                actualPageNumber: actualPage,
              ),
              isFalse,
              reason: 'a delayed automatic page callback must keep playing',
            );

            expect(await adapter.prevSection(), '好的。');
            expect(adapter.onReaderPageChanged(1, actualPageNumber: actualPage),
                isFalse);
            expect(await adapter.nextSection(), '好的。');
            expect(adapter.onReaderPageChanged(2, actualPageNumber: actualPage),
                isFalse);

            final reader = Narration(
              owner: adapter,
              book: Book.mock()..filePath = 'fixture.pdf',
              chapter: () => 'PDF',
              locate: adapter.init,
              next: adapter.next,
              previous: adapter.prev,
              collect: (n) => adapter.collectDetails(
                count: n,
                includeCurrent: true,
              ),
              highlight: adapter.highlightByLocation,
              clear: adapter.stop,
            );
            unawaited(handler.open(reader));
            await audio.wait(() => audio.spoken.isNotEmpty);
            final requestsBeforeTurn = audio.requests.length;
            actualPage = 1;
            expect(adapter.onReaderPageChanged(1, actualPageNumber: actualPage),
                isTrue,
                reason: 'manual reader page changes invalidate narration');
            await handler.close(Object());
            expect(handler.isPlaying, isTrue,
                reason: 'another reader cannot stop this session');
            await handler.close(adapter);
            await pumpEventQueue();
            expect(handler.isPlaying, isFalse);
            expect(audio.requests.length, requestsBeforeTurn,
                reason: 'cancelled lookahead must not send more requests');
            expect(marks.mark, isNull);
            expect(adapter.onReaderPageChanged(2, actualPageNumber: actualPage),
                isFalse,
                reason: 'a late event for the prior automatic turn is stale');
            actualPage = 2;
            expect(
              adapter.onReaderPageChanged(2, actualPageNumber: actualPage),
              isTrue,
              reason: 'returning to that page later is a new manual turn',
            );
          }));
  test(
      'deadline during synthesis, stale timer callbacks and late focus acquisition',
      () => offline(() async {
            await handler.switchTtsType('openai');
            audio.heldText = '2-2';
            final hold = audio.hold = Completer<void>();
            final initial = handler.open(book.reader);
            await audio.wait(() => audio.requests.isNotEmpty);
            late void Function() stale;
            runZoned(() => handler.timer.setMinutes(1),
                zoneSpecification: ZoneSpecification(
              createTimer: (self, parent, zone, duration, callback) {
                stale = callback;
                return parent.createTimer(zone, duration, callback);
              },
            ));
            advance(1);
            await initial;
            await pumpEventQueue();
            expect(handler.timer.value, 0);
            expect(audio.focus, [true, false]);
            final next = _Book(index: 0);
            unawaited(handler.open(next.reader));
            await audio.wait(() => audio.spoken.isNotEmpty);
            handler.timer.setMinutes(10);
            stale();
            hold.complete();
            await pumpEventQueue();
            expect(audio.spoken, ['openai:1-1']);
            expect(next.highlight, 'cfi-0');
            expect(handler.timer.value, 10);
            expect(audio.focus.last, isTrue);
            await handler.close(next);
            expect(audio.focus.last, isFalse);
            final acquiring = Completer<bool>();
            final focus = <bool>[];
            final other = TtsHandler.forTesting(
                currentEngine: () => system,
                activate: (active) async {
                  focus.add(active);
                  return active ? acquiring.future : true;
                });
            final opening = other.open(book.reader);
            await audio.wait(() => focus.isNotEmpty);
            final closing = other.close(book);
            acquiring.complete(true);
            await Future.wait([opening, closing]);
            expect(focus, [true, false]);
            expect(audio.spoken, ['openai:1-1']);
            expect(other.playbackState.value.playing, isFalse);
          }));

  test(
      'immediate repeated turns play only the final destination and release on end',
      () async {
    unawaited(handler.open(book.reader));
    await audio.wait(() => audio.spoken.length == 1);
    unawaited(handler.playPreviousSection());
    unawaited(handler.playNextSection());
    unawaited(handler.playNextSection());
    await audio.wait(() => audio.spoken.length == 2);
    expect(audio.spoken, ['2-2', '3-1']);
    for (final n in [2, 3]) {
      audio.utterance!.complete(1);
      await audio.wait(() => audio.spoken.last == '3-$n');
    }
    audio.utterance!.complete(1);
    await audio.wait(() => audio.focus.last == false);
    expect(audio.focus, [true, false]);
    expect(book.highlight, isNull);
    expect(handler.playbackState.value.playing, isFalse);
  });

  test(
      'an unconfigured voice sends nothing and the default system voice survives a sample',
      () => offline(() async {
            Prefs().removeTtsVoiceModel('system');
            final sample = handler.preview('different voice', 'other');
            await audio.wait(() => audio.spoken.isNotEmpty);
            audio.utterance!.complete(1);
            await sample;
            unawaited(handler.open(book.reader));
            await audio.wait(() => audio.spoken.length == 2);
            expect(audio.voices, ['other', 'default']);
            await handler.switchTtsType('azure');
            Prefs().removeTtsVoiceModel('azure');
            await expectLater(handler.preview('sample', null), throwsException);
            expect(audio.requests, isEmpty);
            expect(handler.ttsStateNotifier.value, TtsStateEnum.paused);
            expect(book.highlight, 'cfi-4');
            expect(audio.focus.last, isFalse);
          }));

  test('a paused online buffer schedules no polling over five minutes',
      () async {
    final timers = <Timer>[];
    final clock = ZoneSpecification(
      createTimer: (_, parent, zone, duration, callback) {
        final timer = parent.createTimer(zone, duration, callback);
        if (duration <= const Duration(minutes: 5)) timers.add(timer);
        return timer;
      },
      createPeriodicTimer: (_, parent, zone, duration, callback) {
        final timer = parent.createPeriodicTimer(zone, duration, callback);
        if (duration <= const Duration(minutes: 5)) timers.add(timer);
        return timer;
      },
    );
    await handler.switchTtsType('openai');
    await offline(() async {
      final reading =
          runZoned(() => handler.open(book.reader), zoneSpecification: clock);
      await audio.wait(() => audio.spoken.isNotEmpty);
      await runZoned(handler.pause, zoneSpecification: clock);
      final requests = audio.requests.length;
      final commands = audio.nativeCommands;
      await pumpEventQueue();
      expect(timers, isNotEmpty, reason: 'synthesis timeouts were observed');
      expect(timers.where((timer) => timer.isActive), isEmpty,
          reason:
              'no pending one-shot or periodic wakeups within five minutes');
      advance(5);
      await pumpEventQueue();
      expect(audio.requests.length, requests);
      expect(audio.nativeCommands, commands);
      expect(audio.spoken, ['openai:2-2']);
      expect(book.highlight, 'cfi-4');
      expect(handler.isPlaying, isFalse);
      await handler.stop();
      await reading;
    });
  });

  testWidgets(
      'EPUB, PDF and settings controls stay attached when switching service and auditioning voices',
      (tester) async {
    debugDefaultTargetPlatformOverride = null;
    audio.install();
    // Inspect controls while requests are outstanding. Actual native play
    // and completion are exercised in the non-widget tests above.
    audio.heldText = '*';
    final hold = audio.hold = Completer<void>();
    const focus = MethodChannel('com.ryanheise.audio_session');
    audio.messenger.setMockMethodCallHandler(focus, (_) async => null);
    final real = TtsHandler();
    audioHandler = real;
    addTearDown(() => real.close(book));
    await tester.binding.setSurfaceSize(const Size(720, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Future<void> display(bool show) => tester.pumpWidget(_app(show
        ? Column(children: [
            const SizedBox(height: 500, child: TtsWidget()),
            const TtsFab(),
            PdfTtsPanel(
                isDocumentReady: true,
                onStartTts: real.play,
                onPrevSentence: real.playPrevious,
                onNextSentence: real.playNext,
                onPrevPage: () async {},
                onNextPage: () async {}),
          ])
        : const SizedBox.shrink()));
    Finder button(Type type, IconData icon) =>
        find.descendant(of: find.byType(type), matching: find.byIcon(icon));
    await offline(() async {
      await real.switchTtsType('openai');
      final speech = OpenAiTtsProvider().getConfig();
      OpenAiTtsProvider().saveConfig({
        ...speech,
        'url': 'https://reader.invalid/v1/chat/completions',
      });
      await display(true);
      await tester.pumpAndSettle();
      expect(find.byType(Slider), findsNWidgets(5));
      expect(
          tester
              .widgetList<Slider>(find.byType(Slider))
              .where((s) => s.onChanged == null),
          hasLength(3),
          reason: 'Chat disables pitch and rate in EPUB, plus rate in PDF');
      await display(false);
      OpenAiTtsProvider().saveConfig(speech);
      await display(true);
      await tester.pumpAndSettle();
      expect(find.byType(Slider), findsNWidgets(5));
      expect(
          tester
              .widgetList<Slider>(find.byType(Slider))
              .where((s) => s.onChanged == null),
          hasLength(1),
          reason: 'Speech supports numeric speed but no pitch');
      await tester.pump();
      expect(audio.requests, isEmpty);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        unawaited(real.open(book.reader));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(audio.requests.first.text, '2-2');
        expect(audio.requests.first.service, 'openai');
        final previous = audio.requests.length;
        expect(
            button(TtsWidget, EvaIcons.pause_circle_outline), findsOneWidget);
        expect(button(PdfTtsPanel, EvaIcons.pause_circle), findsOneWidget);
        expect(button(TtsFab, EvaIcons.pause_circle_outline), findsWidgets);
        real.timer.setMinutes(20);
        await tester.tap(button(PdfTtsPanel, EvaIcons.pause_circle));
        await tester.pump();
        await display(false);
        await tester.pump();
        await display(true);
        await tester.pump();
        expect(audio.requests.length, previous);
        expect(tester.widgetList<Slider>(find.byType(Slider)).first.value, 20);
        await real.switchTtsType('azure');
        await tester.pump();
        expect(button(TtsWidget, EvaIcons.play_circle_outline), findsOneWidget);
        await tester.tap(button(TtsWidget, EvaIcons.play_circle_outline));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(audio.requests[previous].service, 'azure');
        expect(audio.requests[previous].text, '2-2');
        expect(button(PdfTtsPanel, EvaIcons.pause_circle), findsOneWidget);
        expect(button(TtsFab, EvaIcons.pause_circle_outline), findsWidgets);
        await tester.tap(button(TtsWidget, EvaIcons.pause_circle_outline));
        await tester.pump();
        expect(button(PdfTtsPanel, EvaIcons.play_circle), findsOneWidget);
        await tester.tap(button(PdfTtsPanel, Icons.stop_circle_outlined));
        await tester.pump();
        expect(real.timer.value, 0);
        expect(real.playbackState.value.playing, isFalse);
        expect(real.ttsStateNotifier.value, TtsStateEnum.stopped);
      } finally {
        unawaited(real.close(book));
        await tester.pump(const Duration(milliseconds: 500));
        await display(false);
        debugDefaultTargetPlatformOverride = null;
      }
    });
    // Exercise both the main settings action and an individual voice row.
    audio.requests.clear();
    audio.spoken.clear();
    await real.switchTtsType('openai');
    await tester.binding.setSurfaceSize(const Size(820, 2300));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await offline(() async {
      await tester
          .pumpWidget(ProviderScope(child: _app(const NarrateSettings())));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      final field = find.byWidgetPredicate((w) =>
          w is TextField && w.controller?.text == 'Hello, this is a test.');
      await tester.enterText(field, '   ');
      await tester.tap(find.text('Test').first);
      await tester.pump();
      expect(audio.requests, isEmpty);
      final fields =
          tester.widgetList<TextField>(find.byType(TextField)).toList();
      final edited = fields.firstWhere((w) => w.controller?.text == '   ');
      await tester.enterText(find.byWidget(edited), 'audition text');
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await tester.tap(find.text('Test').first);
        await tester.pump();
        expect(audio.requests.single.text, 'audition text');
        final getVoices = L10n.of(tester.element(find.byType(NarrateSettings)))
            .settingsNarrateGetVoiceList;
        await tester.tap(find.text(getVoices));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.text('English'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.text('Ash'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.text('Test').last);
        await tester.pump();
        expect(audio.requests.map((request) => request.text),
            ['audition text', 'audition text']);
        expect(audio.requests.map((request) => request.voice),
            ['saved-online', 'ash']);
        expect(OpenAiTtsProvider().getSelectedVoice(), 'saved-online');
        await real.switchTtsType('system');
        hold.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(real.isPlaying, isFalse);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });
}
