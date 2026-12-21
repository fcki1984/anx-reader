import 'dart:async';

import 'package:anx_reader/service/tts/epub_narration.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test('narration advances while the renderer is suspended, then catches up',
      () async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final painted = <String>[];
    final frame = Completer<void>();
    final cursor = EpubNarration(
      collect: (count) async => List.generate(
          count, (i) => TtsSentence(text: 'part $i', cfi: 'at $i')),
      highlight: (cfi, _) {
        painted.add(cfi);
        return frame.future;
      },
    );
    addTearDown(cursor.clear);
    expect(await cursor.start(() async => 'part 0'), 'part 0');
    Future<String> next() => cursor.step(1, () => fail('renderer is asleep'));
    expect(await next(), 'part 1');
    expect(painted, ['at 1']);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    for (var i = 2; i < 114; i++) {
      expect(await next(), 'part $i');
    }
    expect(cursor.peek(10, true, 1)!.first.text, 'part 113');
    expect(cursor.peek(10, false, 1)!.first.text, 'part 114');
    expect(painted, ['at 1']);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(painted, ['at 1', 'at 113']);
    frame.complete();
  });

  test('long background chapter refills without replaying visible text',
      () async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    var live = 0;
    var refills = 0;
    final painted = <String>[];
    final cursor = EpubNarration(
      collect: (count) async {
        refills++;
        return List.generate(count,
            (i) => TtsSentence(text: 'part ${live + i}', cfi: '${live + i}'));
      },
      highlight: (cfi, visible) async {
        live = int.parse(cfi);
        if (visible) painted.add(cfi);
      },
    );
    addTearDown(cursor.clear);
    expect(await cursor.start(() async => 'part 0'), 'part 0');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    for (var i = 1; i <= 420; i++) {
      expect(await cursor.step(1, () async => 'part ${++live}'), 'part $i');
      expect(cursor.peek(10, true, 1)!.first.cfi, '$i');
    }
    expect(refills, 4);
    expect(painted, isEmpty);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(painted, ['420']);
  });

  test('resume during a refill cannot rewind the renderer to the previous CFI',
      () async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    var live = 0;
    final painted = <int>[];
    final cursor = EpubNarration(
      collect: (_) async => List.generate(
          7, (i) => TtsSentence(text: '${live + i}', cfi: '${live + i}')),
      highlight: (cfi, visible) async {
        live = int.parse(cfi);
        if (visible) painted.add(live);
      },
    );
    addTearDown(cursor.clear);
    await cursor.start(() async => '0');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    Future<String> next() => cursor.step(1, () async {
          final text = '${++live}';
          // The WebView already moved the iterator, but Dart has not received
          // its result. A foreground repaint would seek to the old position.
          if (live == 14) {
            binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
            binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
            binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          }
          return text;
        });
    for (var i = 1; i <= 21; i++) {
      expect(await next(), '$i');
    }
    expect(painted.first, 14);
    expect(cursor.currentCfi, '21');
  });

  test('turn to another section only after the last buffered sentence',
      () async {
    var section = 1;
    final aligned = <String>[];
    final cursor = EpubNarration(
      collect: (_) async => [
        TtsSentence(text: 'start $section', cfi: '$section.1'),
        TtsSentence(text: 'end $section', cfi: '$section.2'),
      ],
      highlight: (cfi, visible) async {
        if (!visible) aligned.add(cfi);
      },
    );
    addTearDown(cursor.clear);
    expect(await cursor.start(() async => 'start 1'), 'start 1');
    Future<String> advance() async => 'start ${++section}';
    expect(await cursor.step(1, advance), 'end 1');
    expect(aligned, isEmpty);
    expect(await cursor.step(1, advance), 'start 2');
    expect(aligned, ['1.2']);
    expect(await cursor.step(1, advance), 'end 2');
    expect(await cursor.step(-1, advance), 'start 2');
    expect(section, 2);
    cursor.clear();
    expect(cursor.peek(10, true, 1), isNull);
  });

  test('stopping during a refill discards a pending foreground highlight',
      () async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final batch = Completer<List<TtsSentence>>();
    final painted = <String>[];
    var first = true;
    final cursor = EpubNarration(
      collect: (_) async {
        if (!first) return batch.future;
        first = false;
        return const [TtsSentence(text: 'a', cfi: 'a')];
      },
      highlight: (cfi, visible) async {
        if (visible) painted.add(cfi);
      },
    );
    addTearDown(cursor.clear);
    await cursor.start(() async => 'a');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    final move = cursor.step(1, () async => 'b');
    await pumpEventQueue();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    cursor.clear();
    batch.complete(const [TtsSentence(text: 'b', cfi: 'b')]);
    await move;
    expect(cursor.currentCfi, isNull);
    expect(painted, isEmpty);
  });

  test('stopped narration ignores a late text batch', () async {
    final batch = Completer<List<TtsSentence>>();
    final cursor = EpubNarration(
      collect: (_) => batch.future,
      highlight: (_, __) async => fail('stale highlight'),
    );
    final starting = cursor.start(() async => 'old');
    await pumpEventQueue();
    cursor.clear();
    batch.complete(const [TtsSentence(text: 'old', cfi: 'old')]);
    await starting;
    expect(cursor.currentCfi, isNull);
  });
}
