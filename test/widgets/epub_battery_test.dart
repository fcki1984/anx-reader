import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/reading_info.dart';
import 'package:anx_reader/models/reading_info.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/page/book_player/minute_clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('EPUB battery requests are lazy, cached per minute and steady',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    const channel = MethodChannel('dev.fluttercommunity.plus/battery');
    var calls = 0;
    Completer<int>? pendingRefresh;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      expect(call.method, 'getBatteryLevel');
      calls++;
      if (calls == 2 && pendingRefresh != null) {
        return pendingRefresh.future;
      }
      return 80 - calls;
    });
    addTearDown(
      () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    var now = DateTime(2026, 12, 25, 18, 0);
    final reader = EpubPlayerState()
      ..chapterCurrentPage = 2
      ..textColor = 'ff222222'
      ..batteryClock = () => now;
    Future<void> refresh(bool show) async {
      Prefs().readingInfo = ReadingInfoModel(
        header: ReadingInfoSectionModel(
            right:
                show ? ReadingInfoEnum.battery : ReadingInfoEnum.bookProgress),
        footer: ReadingInfoSectionModel(
            left: show
                ? ReadingInfoEnum.batteryAndTime
                : ReadingInfoEnum.chapterProgress),
      );
      await t.pumpWidget(
          MaterialApp(home: Scaffold(body: reader.readingInfoWidget())));
      await t.pump();
      await t.pump();
    }

    await refresh(false);
    expect(calls, 0);
    await refresh(true);
    expect(calls, 1);
    expect(find.text('79'), findsNWidgets(2));
    final clockDx = t.getTopLeft(find.byType(MinuteClock)).dx;
    // Immediate page turns reuse the cached reading without another query.
    await refresh(true);
    expect(calls, 1);
    expect(find.text('79'), findsNWidgets(2));
    expect(t.getTopLeft(find.byType(MinuteClock)).dx, clockDx);
    // While the 1-minute refresh is pending, keep showing the previous value
    // and steady clock alignment without a blank flash.
    pendingRefresh = Completer<int>();
    now = now.add(const Duration(minutes: 1));
    await refresh(true);
    expect(calls, 2);
    expect(find.text('79'), findsNWidgets(2));
    expect(t.getTopLeft(find.byType(MinuteClock)).dx, clockDx);
    pendingRefresh.complete(78);
    await t.pump();
    await t.pump();
    expect(find.text('78'), findsNWidgets(2));
    expect(t.getTopLeft(find.byType(MinuteClock)).dx, clockDx);
    await refresh(false);
    expect(calls, 2);
  });
}
