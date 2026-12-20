import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/reading_info.dart';
import 'package:anx_reader/models/reading_info.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('EPUB battery requests are lazy and shared per refresh',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    const channel = MethodChannel('dev.fluttercommunity.plus/battery');
    var calls = 0;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      expect(call.method, 'getBatteryLevel');
      return 80 - ++calls;
    });
    final reader = EpubPlayerState()
      ..chapterCurrentPage = 2
      ..textColor = 'ff222222';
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
    await refresh(true);
    expect(calls, 2);
    expect(find.text('78'), findsNWidgets(2));
    await refresh(false);
    expect(calls, 2);
  });
}
