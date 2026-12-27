import 'dart:convert';
import 'dart:developer' show Timeline;
import 'dart:io';
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/chat_measurement.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:anx_reader/widgets/ai/conversation_drawer.dart';
import 'package:flutter/foundation.dart' show kProfileMode;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _desktopSize = Size(430, 920);
const _period = Duration(milliseconds: 550);
const _parts = [
  'At dusk ',
  'the keeper ',
  'lit the lamp. ',
  'The light ',
  'crossed the bay ',
  'and reached ',
  'the old ferry. ',
  'Its captain ',
  'steered north ',
  'past the rocks ',
  'and arrived ',
  'before midnight.',
];
const _question = 'What happened on the last voyage?';
final _book =
    Book.mock().copyWith(id: 1, title: 'The harbour', filePath: 'bay.epub');

enum _Story { text, pictures, sources }

String _encode(String text) =>
    Uri.encodeComponent(base64Encode(utf8.encode(text)));

String _picture(int seed) {
  final image = img.Image(width: 192, height: 120);
  for (final p in image) {
    p.setRgb(p.x + seed * 20, p.y * 2, (p.x + p.y + seed * 73) % 256);
  }
  return base64Encode(img.encodeJpg(image, quality: 80));
}

AiChatHistoryEntry _story(int rounds, _Story story) {
  final messages = <ChatMessage>[];
  final evidence = <int, BookEvidence>{};
  for (var i = 0; i < rounds; i++) {
    final n = (i + 1).toString().padLeft(3, '0');
    final question = 'Log $n. What could the captain see on the horizon?';
    final answer =
        'Entry $n. A lantern shone across the bay. The tide was still rising.';
    messages.add(story == _Story.pictures && i >= rounds - 2
        ? ChatMessage.human(ChatMessageContent.multiModal([
            ChatMessageContent.text(question),
            ChatMessageContent.image(
                data: _picture(rounds - i), mimeType: 'image/jpeg'),
          ]))
        : ChatMessage.humanText(question));
    if (story == _Story.sources) {
      final passage = BookPassage(
          text: answer, chapter: 'Log $n', locator: 'epubcfi(/6/2!/4/2/1:$n)');
      evidence[messages.length] = BookEvidence(scope: 'read', citations: [
        BookCitation.match(1, passage, 'A lantern'),
      ]);
      messages.add(ChatMessage.ai(
          "<tool-step name='book_content_search' status='success' "
          "input_b64='${_encode('{"keyword":"lantern"}')}' "
          "output_b64='${_encode('{"status":"ok","data":{"returned":1,"total":1}}')}'/>"
          "<reply text_b64='${_encode('**Log $n**\n\n$answer [1]')}'/>"));
    } else {
      messages.add(ChatMessage.ai(answer));
    }
  }
  return AiChatHistoryEntry(
    id: 'Voyage',
    customTitle: 'Voyage',
    serviceId: 'offline',
    model: 'test',
    createdAt: 1,
    updatedAt: 2,
    completed: true,
    bookId: 1,
    bookTitle: _book.title,
    messages: messages,
    evidence: evidence,
  );
}

// Only the model and the library catalogue are fixtures. Exercise the real
// sender, tool-capable runner, checkpoint clock, file store, and chat widgets.
Future<HttpServer> _server() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    final input = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
    expect(input['messages'].last['content'], _question);
    expect(input['tools'], isNotEmpty);
    expect(input['stream'], isTrue);
    final response = request.response
      ..bufferOutput = false
      ..headers.contentType = ContentType('text', 'event-stream');
    final clock = Stopwatch()..start();
    for (final (i, part) in _parts.indexed) {
      final wait = _period * i - clock.elapsed;
      if (wait > Duration.zero) await Future<void>.delayed(wait);
      final chunk = jsonEncode({
        'id': 'offline',
        'object': 'chat.completion.chunk',
        'created': 1,
        'model': 'test',
        'choices': [
          {
            'index': 0,
            'delta': {if (i == 0) 'role': 'assistant', 'content': part},
            'finish_reason': i == _parts.length - 1 ? 'stop' : null,
          }
        ]
      });
      response.write('data: $chunk\n\n');
      await response.flush();
    }
    response.write('data: [DONE]\n\n');
    await response.close();
  });
  return server;
}

// Count actual Flutter cache decisions. A pending request is not a cache hit.
// First-frame delay includes asynchronous scheduling as well as native decode.
class ChatImageCache extends ImageCache {
  @override
  ImageStreamCompleter? putIfAbsent(
      Object key, ImageStreamCompleter Function() loader,
      {ImageErrorListener? onError}) {
    final record = ChatMeasurement.record;
    if (key is! MemoryImage || record == null) {
      return super.putIfAbsent(key, loader, onError: onError);
    }
    final pending = statusForKey(key).pending;
    final timer = Stopwatch()..start();
    var loaded = false;
    final result = super.putIfAbsent(key, () {
      loaded = true;
      return loader();
    }, onError: onError);
    if (!loaded) {
      record(pending ? 'pending' : 'hit');
    } else if (result != null) {
      record('miss');
      late final ImageStreamListener listener;
      listener = ImageStreamListener((info, _) {
        record('imageReady',
            micros: timer.elapsedMicroseconds, bytes: info.sizeBytes);
        info.dispose();
        result.removeListener(listener);
      });
      result.addListener(listener);
    }
    return result;
  }
}

class _Binding extends LiveTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
  @override
  ImageCache createImageCache() => ChatImageCache();
}

void main() {
  final binding = _Binding();
  const output = String.fromEnvironment('CHAT_OUTPUT',
      defaultValue: 'build/chat-baseline.json');
  registerChatBenchmark(
      binding, (report) => File(output).writeAsStringSync(jsonEncode(report)));
}

// Record rows constructed by the lazy list separately from rows intersecting
// its viewport. Offscreen cache rows should not be reported as visible.
class _Sample {
  _Sample(this.t, this.operation, this.trial);
  final WidgetTester t;
  RenderSliverList? _list;
  final String operation;
  final int trial;
  final start = Timeline.now;
  late final int end;
  final events = <List<Object>>[];
  final _pending = <(int, int)>[];
  int chunks = 0;
  void record(String name, {int? micros, int? bytes, int? index, int? length}) {
    events.add([
      Timeline.now - start,
      name,
      micros ?? 0,
      bytes ?? 0,
      if (index != null) index
    ]);
    if (name == 'chunk') chunks++;
    if (name != 'row') return;
    if (_pending.isEmpty) t.binding.addPostFrameCallback((_) => _visible());
    _pending.add((index!, length!));
  }

  void _visible() {
    if (_list?.attached != true) {
      final lists = find.descendant(
        of: find.byType(AiChatStream),
        matching: find.byWidgetPredicate((w) => w is ListView && w.reverse),
      );
      final slivers =
          find.descendant(of: lists, matching: find.byType(SliverList));
      _list = slivers.evaluate().firstOrNull?.renderObject as RenderSliverList?;
    }
    final sliver = _list;
    if (sliver != null) {
      final top = sliver.constraints.scrollOffset;
      final bottom = top + sliver.constraints.remainingPaintExtent;
      final visible = <int>{};
      for (var child = sliver.firstChild;
          child != null;
          child = sliver.childAfter(child)) {
        final start = sliver.childScrollOffset(child)!;
        if (start < bottom && start + child.size.height > top) {
          visible.add(sliver.indexOf(child));
        }
      }
      for (final (i, count) in _pending) {
        if (visible.contains(count - i - 1)) record('visible', index: i);
      }
    }
    _pending.clear();
  }

  Map<String, Object> json(List<FrameTiming> timings) => {
        'operation': operation,
        'trial': trial,
        'us': end - start,
        'events': events,
        if (kProfileMode)
          'frames': [
            for (final frame in timings)
              if (frame.timestampInMicroseconds(FramePhase.buildStart) >=
                      start &&
                  frame.timestampInMicroseconds(FramePhase.buildStart) < end)
                [
                  frame.buildDuration.inMicroseconds,
                  frame.rasterDuration.inMicroseconds,
                  frame.totalSpan.inMicroseconds
                ],
          ],
      };
}

void registerChatBenchmark(LiveTestWidgetsFlutterBinding binding,
    void Function(Map<String, dynamic>) save) {
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  final report = <String, dynamic>{
    'os': Platform.operatingSystemVersion,
    'dart': Platform.version,
    'mode': kProfileMode ? 'profile' : 'debug',
  };
  const repeats = int.fromEnvironment('CHAT_REPEATS', defaultValue: 3);
  for (final story in _Story.values) {
    for (final rounds in [10, 200]) {
      final name = '${story.name}-$rounds';
      testWidgets(name, (t) async {
        SharedPreferences.setMockInitialValues({});
        await Prefs().initPrefs();
        final root =
            await Directory.systemTemp.createTemp('anx-chat-benchmark');
        final server = await _server();
        final samples = <_Sample>[];
        final frames = <FrameTiming>[];
        binding.addTimingsCallback(frames.addAll);
        testDocumentsPathOverride = root.path;
        testCacheDirOverride = root;
        addTearDown(() async {
          binding.removeTimingsCallback(frames.addAll);
          ChatMeasurement.onSample = null;
          await server.close(force: true);
          testDocumentsPathOverride = null;
          testCacheDirOverride = null;
          await root.delete(recursive: true);
        });
        // Keep the Android render view and its semantics root in the device's
        // own coordinates, including when Flutter replaces the test tree.
        // Constrain the desktop window so comparisons there stay repeatable.
        if (!Platform.isAndroid) {
          await binding.setSurfaceSize(_desktopSize);
          addTearDown(() => binding.setSurfaceSize(null));
        }
        await t.pumpAndSettle();
        final size = Platform.isAndroid
            ? t.view.physicalSize / t.view.devicePixelRatio
            : _desktopSize;
        expect(size.isEmpty, isFalse);
        report['platform'] = Platform.operatingSystem;
        report['surface'] = size.toString();
        report['physicalSize'] = t.view.physicalSize.toString();
        report['devicePixelRatio'] = t.view.devicePixelRatio;
        report['refreshHz'] = t.view.display.refreshRate;
        Prefs()
          ..saveAiProviders([
            AiProvider(
              id: 'offline',
              title: 'Offline',
              protocol: AiProtocol.openai,
              model: 'test',
              url: 'http://127.0.0.1:${server.port}/v1',
              apiKeys: const [AiApiKey(id: 'test', key: 'dummy')],
            ),
          ])
          ..selectedAiService = 'offline'
          ..enabledAiToolIds = ['book_content_search']
          ..autoChatTitles = false
          ..setShowHint(HintKey.aiDataSharingConsent, false);
        final entry = _story(rounds, story);
        await AiHistoryStore.upsertEntry(AiChatHistoryEntry(
          id: 'Aside',
          customTitle: 'Aside',
          serviceId: 'offline',
          model: 'test',
          createdAt: 1,
          updatedAt: 1,
          completed: true,
          bookId: 1,
          bookTitle: _book.title,
          messages: [
            ChatMessage.humanText('Other question'),
            ChatMessage.ai('Other answer')
          ],
        ));
        late ValueNotifier<bool> shown;
        late ProviderContainer container;
        AiChat chat() => container.read(aiChatProvider.notifier);
        TextEditingController input() =>
            t.widget<TextField>(find.byType(TextField)).controller!;
        ScrollController scroll() =>
            t.widget<ListView>(find.byType(ListView)).controller!;
        Future<void> settle() async {
          await t.pumpAndSettle(const Duration(milliseconds: 16),
              EnginePhase.sendSemanticsUpdate, const Duration(seconds: 8));
        }

        // With animations disabled, the last frame can settle before the
        // history file is read. Keep that real wait inside the measured span.
        Future<void> waitForChat(String id) async {
          final timeout = Stopwatch()..start();
          while (timeout.elapsed.inSeconds < 8 &&
              (chat().currentSessionId != id ||
                  container.read(aiHistoryProvider).valueOrNull == null ||
                  find.byType(TextField).evaluate().isEmpty)) {
            await t.pump(const Duration(milliseconds: 16));
          }
          await settle();
        }

        Future<void> open() async {
          shown = ValueNotifier(true);
          await t.pumpWidget(ProviderScope(
            key: UniqueKey(),
            overrides: [
              conversationBooksProvider
                  .overrideWith((ref) async => ConversationBooks([_book])),
            ],
            child: MaterialApp(
              navigatorKey: navigatorKey,
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              locale: const Locale('en'),
              home: ValueListenableBuilder<bool>(
                valueListenable: shown,
                builder: (_, visible, __) => visible
                    ? AiChatStream(
                        bookId: 1, bookTitle: _book.title, readerBook: _book)
                    : const SizedBox.shrink(),
              ),
            ),
          ));
          await settle();
          container = ProviderScope.containerOf(
              t.element(find.byType(AiChatStream)),
              listen: false);
          await waitForChat(entry.id);
          expect(chat().currentSessionId, entry.id);
          expect(t.getSize(find.byType(AiChatStream)), size);
          if (story == _Story.pictures) {
            expect(
                find.byWidgetPredicate(
                    (w) => w is Image && w.image is MemoryImage),
                findsWidgets);
          }
        }

        Future<void> exit() async {
          await t.pumpWidget(const SizedBox.expand());
          await settle();
          shown.dispose();
        }

        Future<void> switchChat(String title) async {
          final start = Timeline.now;
          await t.tap(find.byIcon(Icons.forum_outlined).first);
          await settle();
          final ready = Timeline.now;
          ChatMeasurement.record?.call('drawer', micros: ready - start);
          await t.tap(find.text(title));
          await waitForChat(title);
          ChatMeasurement.record
              ?.call('switchContent', micros: Timeline.now - ready);
          expect(chat().currentSessionId, title);
        }

        Future<void> measure(
            String operation, int trial, Future<void> Function() action) async {
          final sample = _Sample(t, operation, trial);
          samples.add(sample);
          ChatMeasurement.onSample = sample.record;
          try {
            await action();
            sample.end = Timeline.now;
          } finally {
            ChatMeasurement.onSample = null;
          }
          debugPrint(
              '$name $operation $trial ${(sample.end - sample.start) ~/ 1000} ms');
        }

        imageCache.clear();
        imageCache.clearLiveImages();
        for (var trial = 0; trial <= repeats; trial++) {
          await AiHistoryStore.upsertEntry(entry);
          await measure(trial == 0 ? 'cold' : 'open', trial, open);
          expect(scroll().offset, 0);
          final original =
              container.read(aiHistoryProvider.notifier).findById(entry.id)!;
          expect(container.read(aiChatProvider).requireValue,
              hasLength(rounds * 2));
          if (story == _Story.sources) {
            expect(find.byType(BookEvidenceView), findsWidgets);
          }
          if (trial == 0) {
            await exit();
            continue;
          }
          await measure('switch', trial, () async {
            input().text = 'Unsent';
            await settle();
            scroll().jumpTo(260);
            await settle();
            expect(scroll().offset, closeTo(260, 1));
            await switchChat('Aside');
            expect(input().text, isEmpty);
            expect(scroll().offset, 0);
            expect(find.byType(BookEvidenceView), findsNothing);
            await switchChat(entry.id);
            expect(input().text, 'Unsent');
            expect(scroll().offset, closeTo(260, 1));
            if (story == _Story.sources) {
              expect(find.byType(BookEvidenceView), findsWidgets);
            }
            scroll().jumpTo(0);
            input().clear();
            await settle();
          });
          await measure('idle', trial,
              () => Future<void>.delayed(_period * (_parts.length - 1)));
          expect(samples.last.events.where((e) => e[1] == 'write'), isEmpty);
          input().text = _question;
          await settle();
          await measure('stream', trial, () async {
            final sample = samples.last;
            final timeout = Stopwatch()..start();
            await t.tap(find.byIcon(Icons.send));
            while (sample.chunks < 11 &&
                chat().isReplying &&
                timeout.elapsed.inSeconds < 18) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            expect(chat().isReplying, isTrue);
            expect(sample.chunks, 11);
            shown.value = false;
            await t.pump();
            expect(find.byType(AiChatStream), findsNothing);
            while (chat().isReplying && timeout.elapsed.inSeconds < 25) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            expect(chat().isReplying, isFalse);
            expect(sample.chunks, _parts.length);
          });
          final events = samples.last.events.map((e) => e[1]).toList();
          expect(
              events.where((e) => e == 'timeline'), hasLength(_parts.length));
          expect(events.where((e) => e == 'interval'), hasLength(2));
          for (final marker in ['draft', 'first', 'manual', 'final']) {
            expect(events.where((e) => e == marker), hasLength(1),
                reason: marker);
          }
          expect(events.where((e) => e == 'write'), hasLength(6));
          expect(
              events.where((e) => e == 'prune').length, inInclusiveRange(1, 2));
          expect(events.where((e) => e == 'reuse').length,
              greaterThanOrEqualTo(4));
          expect(
              events,
              containsAllInOrder([
                'draft',
                'first',
                'interval',
                'interval',
                'manual',
                'chunk',
                'final',
              ]));
          if (story == _Story.pictures) {
            expect(events, contains('diskHit'));
            for (final event in ['compress', 'bubbleBase64', 'imageReady']) {
              expect(
                  events.where((e) => e == event).length, lessThanOrEqualTo(2),
                  reason: event);
            }
          }
          await exit();
          await measure('reopen', trial, open);
          final saved =
              container.read(aiHistoryProvider.notifier).findById(entry.id)!;
          expect(saved.completed, isTrue);
          expect(saved.messages, hasLength(rounds * 2 + 2));
          expect(saved.messages.take(rounds * 2).map((m) => m.toMap()),
              original.messages.map((m) => m.toMap()));
          expect(saved.messages[rounds * 2].contentAsString, _question);
          expect(saved.evidence.map((i, e) => MapEntry(i, e.toJson())),
              entry.evidence.map((i, e) => MapEntry(i, e.toJson())));
          expect(chatAnswerForContext(saved.messages.last.contentAsString),
              _parts.join());
          expect(find.textContaining('before midnight.', findRichText: true),
              findsWidgets);
          await exit();
        }
        if (kProfileMode) {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
        final records = samples.map((s) => s.json(frames)).toList();
        if (kProfileMode) {
          expect(report['refreshHz'], greaterThan(0));
          for (final sample in records.where((s) => s['operation'] != 'idle')) {
            expect(sample['frames'], isNotEmpty,
                reason: '${sample['operation']} timings missing');
          }
        }
        report[name] = records;
        save(report);
      }, timeout: const Timeout(Duration(minutes: 8)));
    }
  }
}
