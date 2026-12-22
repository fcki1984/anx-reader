import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/window_info.dart';
import 'package:anx_reader/utils/window_geometry.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
      'a drag saves once without a theme refresh, closing flushes the last move',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final p = Prefs();
    await p.initPrefs();
    await tester.pump();
    int writes = 0, rebuilds = 0, reads = 0;
    void refresh() => rebuilds++;
    p.addListener(refresh);
    addTearDown(() => p.removeListener(refresh));
    WindowInfo? rect = const WindowInfo(x: 8, y: 1, width: 900, height: 800);
    final tracker = WindowGeometry(read: () async {
      reads++;
      return rect;
    }, write: (v) async {
      writes++;
      await p.saveWindowInfo(v);
    });
    for (int i = 0; i < 100; i++) {
      tracker.onWindowMoved();
      tracker.onWindowResized();
      await tester.pump(const Duration(milliseconds: 5));
    }
    expect(writes, 0);
    await tester.pump(const Duration(milliseconds: 200));
    expect([reads, writes, rebuilds], [1, 1, 0]);
    tracker.onWindowMoved();
    await tester.pump(const Duration(milliseconds: 200));
    expect(writes, 1);
    rect = rect.copyWith(x: -99);
    tracker.onWindowMoved();
    await tracker.flush();
    tracker.onWindowMoved();
    await tester.pump(const Duration(milliseconds: 200));
    expect([reads, writes, rebuilds], [3, 2, 0]);
    expect(p.windowInfo, rect);
    rect = null;
    await WindowGeometry(read: () async => rect).flush();
    expect(p.windowInfo.x, -99);
  });

  testWidgets('the close sample waits for an older read to finish',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    Prefs().prefs = await SharedPreferences.getInstance();
    const a = WindowInfo(x: 2, y: 0, width: 900, height: 800);
    final old = Completer<WindowInfo?>();
    int count = 0;
    final tracker = WindowGeometry(
        read: () async => ++count == 1 ? old.future : a.copyWith(x: 3));
    tracker.onWindowResized();
    await tester.pump(const Duration(milliseconds: 200));
    final closing = tracker.flush();
    old.complete(a);
    await closing;
    expect(Prefs().windowInfo.x, 3);
  });

  testWidgets(
      'a failed close is logged, and reopen keeps the last saved bounds',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = Prefs();
    await prefs.initPrefs();
    final messages = <String>[];
    final log =
        AnxLog.log.onRecord.listen((record) => messages.add(record.message));
    addTearDown(log.cancel);
    const saved = WindowInfo(x: 20, y: 40, width: 900, height: 800);
    const limit = Duration(seconds: 2);
    final first = WindowGeometry(read: () async => saved);
    first.onWindowMoved();
    expect(await runWindowCloseStep('first save', first.flush, limit), isTrue);
    await prefs.prefs.reload();
    expect(prefs.windowInfo, saved);
    final failed = WindowGeometry(
      read: () async => saved.copyWith(x: 35),
      write: (_) async => throw StateError('sensitive input'),
    );
    expect(
        await runWindowCloseStep('final save', failed.flush, limit), isFalse);
    final pending = Completer<void>();
    final closing =
        runWindowCloseStep('close server', () => pending.future, limit);
    await tester.pump(limit);
    expect(await closing, isFalse);
    pending.complete();
    await tester.pump();
    expect(messages.where((e) => e.contains('first save done')), hasLength(1));
    expect(
        messages.where((e) => e.contains('final save failed')), hasLength(1));
    expect(
        messages.where((e) => e.contains('close server failed')), hasLength(1));
    expect(messages.join(), isNot(contains('final save done')));
    expect(messages.join(), isNot(contains('sensitive input')));
    await prefs.prefs.reload();
    expect(prefs.windowInfo, saved);
  });
}
