import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/appearance.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/color_scheme.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:anx_reader/widgets/bookshelf/sync_report_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> start(Map<String, Object> stored) async {
    SharedPreferences.setMockInitialValues(stored);
    await Prefs().initPrefs();
  }

  test(
      'an upgrade keeps custom colors and paper, local chapter and deletion state stay out of backups',
      () async {
    await start({
      'themeColor': 0xFF335577,
      'localBookChapter.8': 'private',
      pendingAiHistoryDeletesKey: 'pending'
    });
    final p = Prefs();
    expect(p.themeColor, const Color(0xFF335577));
    final paper = p.readTheme.toJson();
    p.bookshelfListView = true;
    await p.saveThemeToPrefs(ReaderPalette.indigo.seed);
    expect(p.readTheme.toJson(), paper);
    expect(p.bookshelfListView, isTrue);
    final backup = await p.buildPrefsBackupMap();
    expect(backup.containsKey('localBookChapter.8'), isFalse);
    expect(backup.containsKey(pendingAiHistoryDeletesKey), isFalse);
    await p.applyPrefsBackupMap({
      pendingAiHistoryDeletesKey: {'type': 'string', 'value': 'foreign'}
    });
    expect(p.prefs.getString(pendingAiHistoryDeletesKey), 'pending');
  });

  test('preset foregrounds meet contrast targets in light, dark and OLED', () {
    void contrast(Color a, Color b) {
      final values = [a.computeLuminance(), b.computeLuminance()]..sort();
      expect((values.last + .05) / (values.first + .05),
          greaterThanOrEqualTo(4.5));
    }

    for (final preset in ReaderPalette.values) {
      for (final brightness in Brightness.values) {
        for (final oled in [false, true]) {
          final c =
              ReaderPalette.scheme(Color(preset.seed), brightness, oled: oled);
          contrast(c.onSurface, c.surface);
          contrast(c.onSurfaceVariant, c.surfaceContainer);
          contrast(c.onPrimary, c.primary);
          contrast(c.onPrimaryContainer, c.primaryContainer);
          if (oled && brightness == Brightness.dark)
            expect(c.surface, Colors.black);
        }
      }
    }
  });

  Future<void> mount(WidgetTester tester, Widget content) async {
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: Prefs(),
        child: Builder(builder: (context) {
          final p = context.watch<Prefs>();
          return MaterialApp(
            supportedLocales: L10n.supportedLocales,
            localizationsDelegates: L10n.localizationsDelegates,
            locale: const Locale('en'),
            theme: colorSchema(p, context, Brightness.light),
            home: Scaffold(body: content),
          );
        })));
    await tester.pumpAndSettle();
  }

  testWidgets(
      'a fresh library starts with Pine covers, changing theme preserves list mode',
      (tester) async {
    await start({});
    expect(Prefs().themeColor, Color(ReaderPalette.pine.seed));
    expect(Prefs().bookshelfListView, isFalse);
    await mount(tester, const AppearanceSetting());
    await tester.tap(find.text('Indigo'));
    await tester.pumpAndSettle();
    expect(Prefs().themeColor, Color(ReaderPalette.indigo.seed));
    await tester.scrollUntilVisible(find.text('List'), 250,
        scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(find.text('List'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('List'));
    await tester.pumpAndSettle();
    expect(Prefs().bookshelfListView, isTrue);
    await tester.scrollUntilVisible(find.text('Pine'), -250,
        scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(find.text('Pine'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pine'));
    await tester.pumpAndSettle();
    expect(Prefs().themeColor, Color(ReaderPalette.pine.seed));
    expect(Prefs().bookshelfListView, isTrue);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
      'partial sync separates module failures from publication and offers retry',
      (tester) async {
    await start({});
    var retries = 0;
    final report = SyncV2Report(
        completedAt: DateTime(2026, 1, 1),
        modules: {
          SyncV2Module.library: SyncV2Status.completed,
          SyncV2Module.bookMemory: SyncV2Status.disabled,
          SyncV2Module.settings: SyncV2Status.disabled,
          SyncV2Module.aiHistory: SyncV2Status.failed,
          SyncV2Module.manifest: SyncV2Status.completed,
        },
        notesMerged: 2,
        remoteStateUploaded: true);
    await mount(
        tester,
        SingleChildScrollView(
            child: SyncReportView(report: report, onRetry: () => retries++)));
    expect(find.text('Sync partially complete'), findsOneWidget);
    expect(find.textContaining('2 notes'), findsOneWidget);
    expect(find.textContaining('Other devices may still need'), findsOneWidget);
    expect(find.text('Retry needed'), findsOneWidget);
    expect(find.text('Off'), findsOneWidget);
    expect(find.text('Sync legacy chapter summaries'), findsNothing);
    await tester.tap(find.text('Sync again'));
    expect(retries, 1);
    expect(tester.takeException(), isNull);
  });
}
