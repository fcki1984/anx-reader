import 'dart:io';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/version_check_type.dart';
import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/page/home_page/statistics_page.dart';
import 'package:anx_reader/page/book_player/comic/comic_reading_page.dart';
import 'package:anx_reader/page/settings_page/settings_page.dart';
import 'package:anx_reader/providers/statistic_data.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/models/tag.dart';
import 'package:anx_reader/page/changelog_screen.dart';
import 'package:anx_reader/page/iap_page.dart';
import 'package:anx_reader/page/settings_page/advanced.dart';
import 'package:anx_reader/widgets/settings/settings_route.dart';
import 'package:anx_reader/page/home_page.dart';
import 'package:anx_reader/page/home_page/bookshelf_page.dart';
import 'package:anx_reader/page/home_page/notes_page.dart';
import 'package:anx_reader/page/onboarding_screen.dart';
import 'package:anx_reader/page/settings_page/narrate.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/tags.dart';
import 'package:anx_reader/providers/tts_providers.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/initialization_check.dart';
import 'package:anx_reader/service/tts/models/tts_voice.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/conversation_drawer.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_registry.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart' as app;
import 'package:shared_preferences/shared_preferences.dart';

class _Books extends BookList {
  @override
  Future<List<List<Book>>> build() async => [];
}

class _Tags extends TagList {
  @override
  Future<List<Tag>> build() async => [];
}

class _OfflineSync extends Notifier<SyncStateModel> implements Sync {
  @override
  SyncStateModel build() => Sync.initialState;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _History extends StateNotifier<AsyncValue<List<AiChatHistoryEntry>>>
    implements AiHistoryNotifier {
  _History() : super(const AsyncData([]));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<L10n> mount(WidgetTester t, Widget page) async {
  t.view.physicalSize = const Size(580, 940);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [
      syncProvider.overrideWith(_OfflineSync.new),
      bookListProvider.overrideWith(_Books.new),
      tagListProvider.overrideWith(_Tags.new),
      aiHistoryProvider.overrideWith((ref) => _History()),
      conversationBooksProvider
          .overrideWith((ref) async => ConversationBooks([])),
      ttsVoicesProvider.overrideWith((ref) async => [
            for (int i = 0; i < 100; i++)
              TtsVoice(
                  shortName: 'voice-$i', name: 'Voice $i', locale: 'en-US'),
          ]),
    ],
    child: app.ChangeNotifierProvider.value(
      value: Prefs(),
      child: MaterialApp(
        navigatorKey: navigatorKey,
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: page,
      ),
    ),
  ));
  await t.pumpAndSettle();
  return L10n.of(t.element(find.byWidget(page)));
}

void main() {
  setUp(() async {
    rootBundle.clear();
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    testDocumentsPathOverride = '/unused';
    addTearDown(() {
      rootBundle.clear();
      testDocumentsPathOverride = null;
    });
  });

  testWidgets('onboarding is the first page and never appears over the shelf',
      (t) async {
    await t.runAsync(InitializationCheck.init);
    expect(InitializationCheck.status, VersionCheckType.firstLaunch);
    await mount(t, const HomePage());
    expect(find.byType(OnboardingScreen), findsOneWidget);
    expect(find.byType(BookshelfPage), findsNothing);
    await t.pump(const Duration(seconds: 1));
    expect(find.byType(OnboardingScreen), findsOneWidget);
  });

  testWidgets(
      'an update stays inline until closed or viewed, even after 800 ms',
      (t) async {
    await t.runAsync(InitializationCheck.init);
    Prefs().lastAppVersion = '1.0.0';
    final l = await mount(t, const HomeNavigation());
    final banner = find.textContaining(l.whatsNew);
    expect(banner, findsOneWidget);
    expect(find.byType(BookshelfPage), findsOneWidget);
    final nav = Navigator.of(t.element(banner));
    nav.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Book'))));
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 1));
    expect(find.byType(ChangelogScreen), findsNothing);
    expect(find.text('Book'), findsOneWidget);
    nav.pop();
    await t.pumpAndSettle();
    await t.tap(find.byType(CloseButton));
    await t.pumpAndSettle();
    expect(banner, findsNothing);
    expect(InitializationCheck.status, VersionCheckType.normal);
    Prefs().lastAppVersion = '1.0.0';
    await t.pumpAndSettle();
    await t.tap(banner);
    await t.pumpAndSettle();
    expect(find.byType(ChangelogScreen), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(banner, findsNothing);
    expect(InitializationCheck.status, VersionCheckType.normal);
  });

  Future<void> prepareTemporaryLibrary(WidgetTester t) async {
    final dir = (await t.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('reader-home-');
      testDocumentsPathOverride = dir.path;
      await Directory('${dir.path}/databases').create();
      await initBasePath();
      await DBHelper().initDB();
      return dir;
    }))!;
    addTearDown(() async {
      await DBHelper.close();
      await dir.delete(recursive: true);
    });
  }

  testWidgets('one AI composer and note query across 580-680-580 and back',
      (t) async {
    await prepareTemporaryLibrary(t);
    Prefs().statisticsDashboardTiles = [
      StatisticsDashboardTileType.readingDaysTotal
    ];
    final l = await mount(t, const HomeNavigation());
    final ai = find.byType(AiChatStream);
    final allAi = find.byType(AiChatStream, skipOffstage: false);
    final notes = find.byType(NotesPage);
    final shelf = find.byType(BookshelfPage);
    expect(allAi, findsNothing);
    final shelfState = t.state(shelf);
    Future<void> settle() async {
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
    }

    Future<void> resize(double width) async {
      t.view.physicalSize = Size(width, 940);
      await settle();
    }

    await resize(680);
    expect(t.state(shelf), same(shelfState));
    await resize(580);
    expect(t.state(shelf), same(shelfState));
    await t.tap(find.text(l.navBarNotes).first);
    await settle();
    final noteState = t.state(notes);
    await t.enterText(find.byType(TextField), 'Keep query');
    await t.tap(find.text(l.navBarAI));
    await settle();
    final composer = t.state<AiChatStreamState>(ai);
    composer.inputController.text = 'Keep draft';
    await resize(680);
    expect(t.state(ai), same(composer));
    expect(allAi, findsOneWidget);
    await t.tap(find.text(l.navBarBookshelf));
    await settle();
    expect(ai, findsNothing);
    await t.tap(find.text(l.navBarNotes).first);
    await settle();
    expect(t.state(notes), same(noteState));
    expect(find.text('Keep query'), findsOneWidget);
    await t.tap(find.text(l.navBarAI));
    await settle();
    await resize(580);
    expect(t.state(ai), same(composer));
    expect(composer.inputController.text, 'Keep draft');
    expect(allAi, findsOneWidget);
    await t.tap(find.byIcon(Icons.forum_outlined));
    await settle();
    expect(find.byType(Drawer), findsOneWidget);
    await t.binding.handlePopRoute();
    await settle();
    expect(find.byType(Drawer), findsNothing);
    expect(ai, findsOneWidget);
    await t.binding.handlePopRoute();
    await settle();
    expect(t.state(notes), same(noteState));
    expect(ai, findsNothing);
    expect(find.text('Keep query'), findsOneWidget);

    final container = ProviderScope.containerOf(t.element(notes));
    expect(container.exists(statisticDataProvider), isFalse);
    await t.tap(find.text(l.navBarStatistics));
    await settle();
    expect(find.byType(StatisticPage), findsOneWidget);
    await t.scrollUntilVisible(find.text(l.statisticMonth), 240,
        scrollable: find
            .descendant(
                of: find.byKey(const PageStorageKey('home-statistics')),
                matching: find.byType(Scrollable))
            .first);
    await settle();
    await t.tap(find.text(l.statisticMonth));
    await settle();
    expect(container.read(statisticDataProvider.notifier).selectedMode,
        ChartMode.month);
    await t.tap(find.text(l.navBarBookshelf));
    await settle();
    expect(find.byType(StatisticPage, skipOffstage: false), findsNothing);
    await resize(680);
    await t.tap(find.text(l.navBarStatistics));
    await settle();
    expect(container.read(statisticDataProvider.notifier).selectedMode,
        ChartMode.month);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'Windows home keeps the selected setting across rail and bottom navigation',
      (t) async {
    await prepareTemporaryLibrary(t);
    final l = await mount(t, const HomeNavigation());
    Future<void> resize(double width) async {
      t.view.physicalSize = Size(width, 820);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    }

    await resize(1440);
    final settings = find.widgetWithText(NavigationRail, l.navBarSettings);
    await t.tap(
        find.descendant(of: settings, matching: find.text(l.navBarSettings)));
    await t.pumpAndSettle();
    final comic =
        find.widgetWithText(SettingsPageBuilder, l.comicReadingDefaults);
    expect(comic.hitTestable(), findsOneWidget);
    await t.tap(comic);
    await t.pumpAndSettle();
    final state = t.state(find.byType(ComicSettings));
    for (final width in [1000.0, 550.0, 1440.0, 550.0]) {
      await resize(width);
      expect(t.state(find.byType(ComicSettings)), same(state));
      expect(comic, width > 600 ? findsOneWidget : findsNothing);
      expect(find.byType(NavigationRail),
          width > 600 ? findsOneWidget : findsNothing);
      expect(find.byType(NavigationBar),
          width > 600 ? findsNothing : findsOneWidget);
    }
    await t.tap(find.text(l.navBarAI));
    await t.pumpAndSettle();
    expect(find.byType(AiChatStream), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.byType(AiChatStream), findsNothing);
    expect(t.state(find.byType(ComicSettings)), same(state));
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(comic.hitTestable(), findsOneWidget);
    expect(find.byType(SettingsPageBody), findsNothing);
    expect(find.byType(BookshelfPage), findsNothing);
    await t.tap(find.text(l.navBarBookshelf).first);
    await t.pumpAndSettle();
    expect(find.byType(BookshelfPage), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
      'Android opens purchase and replays the guides on a single material route',
      (t) async {
    await t.runAsync(InitializationCheck.init);
    InitializationCheck.acknowledge();
    final l = await mount(t, const Scaffold(body: Text('Settings')));
    final context = t.element(find.text('Settings'));
    final nav = Navigator.of(context);
    nav.push(settingsRoute(const IAPPage(), context: context));
    await t.pumpAndSettle();
    expect(find.byType(IAPPage), findsOneWidget);
    expect(ModalRoute.of(t.element(find.byType(IAPPage))),
        isA<MaterialPageRoute<void>>());
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);
    nav.push(settingsRoute(const Scaffold(body: AdvancedSetting()),
        context: context));
    await t.pumpAndSettle();
    for (final (label, type) in [
      (l.viewOnboarding, OnboardingScreen),
      (l.viewChangelog, ChangelogScreen)
    ]) {
      await t.scrollUntilVisible(find.text(label), 220,
          scrollable: find.byType(Scrollable).first);
      await t.pumpAndSettle();
      await t.tap(find.text(label));
      await t.pumpAndSettle();
      expect(find.byType(type), findsOneWidget);
      expect(ModalRoute.of(t.element(find.byType(type))),
          isA<MaterialPageRoute<void>>());
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byType(AdvancedSetting), findsOneWidget);
      expect(InitializationCheck.status, VersionCheckType.normal);
    }
  });

  testWidgets('only selected voice highlights across theme and motion changes',
      (t) async {
    Prefs().setTtsVoiceModel('system', 'voice-94');
    bool reduce = false;
    bool dark = false;
    late StateSetter update;
    final l = await mount(t, StatefulBuilder(builder: (context, setState) {
      update = setState;
      return MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduce),
          child: Theme(
              data: dark ? ThemeData.dark() : ThemeData.light(),
              child: const Scaffold(body: NarrateSettings())));
    }));
    await t.tap(find.text(l.settingsNarrateGetVoiceList));
    await t.pumpAndSettle();
    for (int i = 0; i < 4; i++) {
      update(() => dark = !dark);
      await t.pump();
    }
    final current = find.text(l.settingsNarrateVoiceModelClickToView);
    await t.ensureVisible(current);
    await t.pumpAndSettle();
    await t.tap(current);
    await t.pump();
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    expect(find.byType(ExpansionTile), findsNWidgets(100));
    expect(find.byType(TweenAnimationBuilder<Color?>), findsOneWidget);
    expect(find.text('Voice 94').last.hitTestable(), findsOneWidget);
    update(() => reduce = true);
    await t.pump();
    expect(find.byType(TweenAnimationBuilder<Color?>), findsNothing);
    await t.ensureVisible(current);
    await t.pumpAndSettle();
    await t.tap(current);
    await t.pump();
    await t.pump();
    expect(find.text('Voice 94').last.hitTestable(), findsOneWidget);
    expect(find.byType(TweenAnimationBuilder<Color?>), findsNothing);
  });
}
