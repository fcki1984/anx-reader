import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/page/home_page/statistics_page.dart';
import 'package:anx_reader/page/settings_page/reading.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/statistic/statistics_dashboard.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart' as provider;

Widget _application(Widget page) => ProviderScope(
      child: provider.ChangeNotifierProvider<Prefs>.value(
        value: Prefs(),
        child: MaterialApp(
          navigatorKey: navigatorKey,
          navigatorObservers: [FlutterSmartDialog.observer],
          builder: FlutterSmartDialog.init(),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('en'),
          home: Builder(builder: (context) {
            AnxToast.init(context);
            return page;
          }),
        ),
      ),
    );

void registerStatisticsSettingsTest(int Function() bookId) {
  testWidgets('Reading settings and dashboard with reading time',
      (tester) async {
    await tester
        .pumpWidget(_application(const Scaffold(body: ReadingSettings())));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(ReadingSettings), findsOneWidget);
    expect(tester.takeException(), isNull);
    debugPrint('ANX_READING_SETTINGS_VISIBLE');
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpWidget(const SizedBox.shrink());

    await readingTimeDao.insertReadingSession(
        bookId: bookId(), readingTime: 1234, startedAt: DateTime.now());
    await tester.pumpWidget(_application(const StatisticPage()));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(find.byType(StatisticsDashboard), findsOneWidget);
    expect(find.textContaining('NaN'), findsNothing);
    expect(find.textContaining('1 day streak'), findsWidgets);
    expect(tester.takeException(), isNull);
    debugPrint('ANX_STATISTICS_VISIBLE');
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 350));
    expect(tester.takeException(), isNull);
    debugPrint(
        'Android dashboard: PASS reading settings and populated statistics');
  });
}
