// Standalone Debug target driven by scripts/windows_tts_smoke.ps1. The host
// samples this process and closes its real window during an utterance.
import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/tts/online_tts.dart';
import 'package:anx_reader/service/tts/system_tts.dart';
import 'package:anx_reader/service/tts/tts_factory.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/utils/window_geometry.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:window_manager/window_manager.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  final log = File(Platform.environment['ANX_TTS_TEST_EVENTS']!);
  void mark(String event) =>
      log.writeAsStringSync('$event\n', mode: FileMode.append, flush: true);
  try {
    SharedPreferences.setMockInitialValues({'ttsService': 'system'});
    await Prefs().initPrefs();
    await windowManager.ensureInitialized();
    await windowManager.show();
    await windowManager.unmaximize();
    var writes = 0, refreshes = 0, logs = 0;
    void onRefresh() => refreshes++;
    final logSub = AnxLog.log.onRecord.listen((_) => logs++);
    final geometry = WindowGeometry(write: (info) async {
      writes++;
      await Prefs().saveWindowInfo(info);
    });
    Prefs().addListener(onRefresh);
    windowManager.addListener(geometry);
    final original = await windowManager.getBounds();
    for (var i = 1; i <= 30; i++) {
      await windowManager.setBounds(original.shift(Offset(i.toDouble(), 0)));
      // Windows only emits moved at the end of a native drag.
      geometry.onWindowMoved();
      await Future<void>.delayed(const Duration(milliseconds: 8));
    }
    await Future<void>.delayed(const Duration(milliseconds: 450));
    final settled = writes;
    await windowManager.setBounds(original);
    geometry.onWindowMoved();
    await geometry.flush();
    windowManager.removeListener(geometry);
    Prefs().removeListener(onRefresh);
    await logSub.cancel();
    final actual = await windowManager.getBounds();
    final saved = Prefs().windowInfo;
    mark(
        'geometry dragWrites=$settled totalWrites=$writes refreshes=$refreshes logs=$logs');
    if (settled < 1 ||
        writes != settled + 1 ||
        refreshes != 0 ||
        (saved.x - actual.left).abs() > 1 ||
        (saved.y - actual.top).abs() > 1) {
      throw StateError('desktop window persistence');
    }
    final engine = SystemTts();
    final native = engine.flutterTts;
    await engine.setAwaitOptions();
    await native.setPitch(1);
    await native.setSpeechRate(0.7);
    var starts = 0, ends = 0;
    native.setStartHandler(() => starts++);
    native.setCompletionHandler(() => ends++);
    final handler = TtsHandler.forTesting(
      currentEngine: () => TtsFactory().current,
      activate: (active) async => true,
    );
    Future<void> check(String text) async {
      final before = ends;
      final result = await native.speak(text).timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          final wav = File(Platform.environment['ANX_TTS_TEST_WAV']!);
          final size = wav.existsSync() ? wav.lengthSync() : 0;
          throw StateError(
              'SAPI timeout starts=$starts ends=$ends wavBytes=$size');
        },
      );
      for (var i = 0; i < 100 && ends == before; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      if (result != 1 || ends != before + 1) {
        throw StateError('completion mismatch');
      }
    }

    Future<void> sample(String stage) async {
      await Future<void>.delayed(const Duration(milliseconds: 350));
      mark('$stage starts=$starts ends=$ends');
      await Future<void>.delayed(const Duration(milliseconds: 450));
    }

    await check('A & B < 2. “你好！”');
    await sample('idle');
    for (var batch = 1; batch <= 4; batch++) {
      for (var i = 0; i < 50; i++) {
        await check('One.');
      }
      await sample('batch-$batch');
    }

    // Trigger cancellation with a pending result, then start a short sentence
    // immediately. A purged stream must never finish that next sentence.
    final long = List.filled(500, 'One two three.').join(' ');
    Future<Future<int> Function()> startLong() async {
      final before = starts;
      final pending = native.speak(long).then((value) => value as int);
      for (var i = 0; i < 100 && starts == before; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      if (starts != before + 1) throw StateError('missing start');
      return () => pending;
    }

    for (var i = 0; i < 25; i++) {
      final before = ends;
      final pending = await startLong();
      await engine.stop();
      if (await pending().timeout(const Duration(seconds: 5)) != 0 ||
          ends != before) {
        throw StateError('late completion after stop');
      }
      await check('Next.');
    }
    await sample('rapid');
    for (var i = 0; i < 25; i++) {
      final before = ends;
      final initialStarts = starts;
      final pending = handler.preview(long, null);
      for (var i = 0; i < 100 && starts == initialStarts; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      if (starts != initialStarts + 1) {
        throw StateError('switch attempted before native speech started');
      }
      await handler.switchTtsType('openai');
      await pending.timeout(const Duration(seconds: 5));
      if (handler.tts is! OnlineTts || ends != before) {
        throw StateError('late completion after switch');
      }
      await handler.switchTtsType('system');
      await check('Back.');
    }
    await sample('switch');
    await engine.stop();
    final stopped = ends;
    await sample('released');
    if (ends != stopped || ends != 251) {
      throw StateError('unexpected completion');
    }
    await startLong();
    native
        .setCompletionHandler(() => mark('FAIL late completion during close'));
    mark('close');
  } catch (error) {
    // Only print the fixture's own invariant. OS failures can include paths.
    final reason = error is StateError ? error.message : error.runtimeType;
    mark('FAIL $reason');
    exitCode = 1;
  }
}
