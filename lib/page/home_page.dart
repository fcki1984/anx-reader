import 'package:anx_reader/service/book.dart' show repairMissingCovers;
import 'package:anx_reader/utils/anx_ui.dart';
import 'dart:async';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/enums/version_check_type.dart';
import 'package:anx_reader/page/onboarding_screen.dart';
import 'package:anx_reader/page/settings_page/advanced.dart' show showChangelog;
import 'package:anx_reader/providers/statistic_data.dart';
import 'package:anx_reader/service/initialization_check.dart';
import 'package:anx_reader/page/home_page/bookshelf_page.dart';
import 'package:anx_reader/page/home_page/notes_page.dart';
import 'package:anx_reader/page/home_page/settings_page.dart';
import 'package:anx_reader/page/home_page/statistics_page.dart';
import 'package:anx_reader/service/receive_file/receive_share.dart';
import 'package:anx_reader/service/vibration_service.dart';
import 'package:anx_reader/utils/check_update.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/load_default_font.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/iap.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/settings/about.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:provider/provider.dart' show SelectContext;
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

WebViewEnvironment? webViewEnvironment;
bool webView2Missing = false;

// Neither receiving the launch intent nor checking WebView2 requires cloud sync.
StreamSubscription<dynamic>? startHomeServices(
  WidgetRef ref, {
  required AnxPlatformEnum platform,
}) {
  Future<void> sync() async {
    try {
      final service = ref.read(syncProvider.notifier);
      await service.init();
      if (!ref.context.mounted || !Prefs().cloudSyncEnabled) return;
      await service.syncData(SyncDirection.both, ref,
          trigger: SyncTrigger.auto);
    } catch (error) {
      AnxLog.warning('Startup sync failed (${error.runtimeType})');
    }
  }

  Future<void> prepareLibrary() async {
    if (platform == AnxPlatformEnum.windows) {
      try {
        await _checkWindowsWebview(ref.context);
      } catch (error) {
        AnxLog.warning('WebView2 check failed (${error.runtimeType})');
      }
    }
    // Cover extraction can use WebView2, so keep that dependency in order.
    if (ref.context.mounted && DBHelper.needsCoverRepair) {
      DBHelper.needsCoverRepair = false;
      await repairMissingCovers();
    }
  }

  if (Prefs().cloudSyncEnabled) unawaited(sync());
  unawaited(prepareLibrary());
  if (platform == AnxPlatformEnum.android ||
      platform == AnxPlatformEnum.ios ||
      platform == AnxPlatformEnum.ohos) {
    return receiveShareIntent(ref);
  }
  return null;
}

Future<void> _checkWindowsWebview(BuildContext context) async {
  final availableVersion = await WebViewEnvironment.getAvailableVersion();
  if (!context.mounted) return;
  AnxLog.info('WebView2 version: $availableVersion');

  webView2Missing = availableVersion == null || availableVersion.isEmpty;
  if (webView2Missing) {
    showWebView2Install(context);
  } else {
    final environment = await WebViewEnvironment.create(
      settings: WebViewEnvironmentSettings(
          userDataFolder: (await getAnxTempDir()).path),
    );
    if (context.mounted) {
      webViewEnvironment = environment;
    } else {
      await environment.dispose();
    }
  }
}

void showWebView2Install(BuildContext context) {
  showDialog<void>(
    context: context,
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: const Icon(Icons.info_outline),
      content: Text(L10n.of(context).webview2NotInstalled),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(L10n.of(context).navBarBookshelf),
        ),
        TextButton(
          onPressed: () => launchUrl(
              Uri.parse(
                  'https://developer.microsoft.com/en-us/microsoft-edge/webview2'),
              mode: LaunchMode.externalApplication),
          child: Text(L10n.of(context).webview2Install),
        ),
      ],
    ),
  );
}

class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<ConsumerStatefulWidget> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage> {
  bool _onboarding = InitializationCheck.status == VersionCheckType.firstLaunch;
  StreamSubscription<dynamic>? _shares;

  @override
  void dispose() {
    _shares?.cancel();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    if (!_onboarding) {
      WidgetsBinding.instance.addPostFrameCallback((_) => initAnx());
    }
  }

  Future<void> _showDbUpdatedDialog(int oldVersion) async {
    final version = InitializationCheck.currentVersion?.split('+').first ?? '';
    DBHelper.upgradedFrom = null;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (context) => AlertDialog(
        title: Text(L10n.of(context).commonAttention),
        scrollable: true,
        content: Text(L10n.of(context)
            .libraryUpgradeNotice(currentDbVersion, oldVersion, version)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(L10n.of(context).commonOk),
          ),
        ],
      ),
    );
  }

  void initAnx() {
    if (!mounted) return;
    unawaited(AiHistoryStore.ensureMigrated().catchError((Object error) {
      AnxLog.warning(
          'Could not migrate conversations (${error.runtimeType}). Will retry when opened.');
    }));
    if (EnvVar.enableInAppPurchase) {
      ref.read(iapProvider.future);
    }
    AnxToast.init(context);
    checkUpdate(false, from: context);
    _shares ??= startHomeServices(ref, platform: AnxPlatform.type);
    loadDefaultFont();

    final upgradedFrom = DBHelper.upgradedFrom;
    if (upgradedFrom != null) unawaited(_showDbUpdatedDialog(upgradedFrom));
  }

  @override
  Widget build(BuildContext context) {
    if (!_onboarding) return const HomeNavigation();
    return Scaffold(
      body: OnboardingScreen(onComplete: () {
        if (!_onboarding) return;
        InitializationCheck.acknowledge();
        setState(() => _onboarding = false);
        WidgetsBinding.instance.addPostFrameCallback((_) => initAnx());
      }),
    );
  }
}

/// One content tree for both layouts. Only the note filters and chat composer
/// need to stay mounted offstage. The other tabs restore from PageStorage.
class HomeNavigation extends ConsumerStatefulWidget {
  const HomeNavigation({super.key});

  @override
  ConsumerState<HomeNavigation> createState() => _HomeNavigationState();
}

class _HomeNavigationState extends ConsumerState<HomeNavigation> {
  String _currentTab = 'bookshelf';
  String _beforeChat = 'bookshelf';
  final _visited = <String>{};
  final _controllers = <String, ScrollController>{};

  ScrollController _controller(String tab) =>
      _controllers.putIfAbsent(tab, ScrollController.new);

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final navigation = context.select((Prefs p) => (
          statistics: p.bottomNavigatorShowStatistics,
          ai: p.bottomNavigatorShowAI && EnvVar.enableAIFeature,
          notes: p.bottomNavigatorShowNote,
          autoHide: p.autoHideBottomBar,
          lastVersion: p.lastAppVersion,
        ));
    final l = L10n.of(context);
    final items = [
      ('bookshelf', Icons.auto_stories_outlined, l.navBarBookshelf),
      if (navigation.statistics)
        ('statistics', Icons.bar_chart_rounded, l.navBarStatistics),
      if (navigation.ai) ('ai', Icons.auto_awesome_outlined, l.navBarAI),
      if (navigation.notes)
        ('notes', Icons.sticky_note_2_outlined, l.navBarNotes),
      ('settings', Icons.settings_outlined, l.navBarSettings),
    ];
    int indexOf(String tab) => items.indexWhere((item) => item.$1 == tab);
    if (indexOf(_currentTab) < 0) _currentTab = 'bookshelf';
    final currentIndex = indexOf(_currentTab);

    if (_visited.contains('statistics') && navigation.statistics) {
      // Retain the selected period, not the dashboard and ranking widgets.
      ref.listen(statisticDataProvider, (_, __) {});
    }

    void select(String tab) {
      if (_currentTab == tab) return;
      if (_currentTab == 'ai' &&
          ModalRoute.of(context)?.willHandlePopInternally == true) {
        // The conversation drawer owns a local history entry even when
        // the rail remains visible next to it.
        Navigator.of(context).pop();
      }
      FocusManager.instance.primaryFocus?.unfocus();
      setState(() {
        if (tab == 'ai') _beforeChat = _currentTab;
        _visited.add(tab);
        _currentTab = tab;
      });
    }

    void onBottomTap(int index) {
      final tab = items[index].$1;
      if (tab == _currentTab) return;
      unawaited(VibrationService.selection());
      select(tab);
    }

    final colors = Theme.of(context).colorScheme;
    final destinations = [
      for (final (_, icon, label) in items)
        NavigationDestination(
          icon: Icon(icon,
              size: AnxUi.navigationIcon, color: colors.onSurfaceVariant),
          selectedIcon: Icon(icon,
              size: AnxUi.navigationIcon, color: colors.onPrimaryContainer),
          label: label,
        ),
    ];
    final chat = _currentTab == 'ai';
    final previous = indexOf(_beforeChat) < 0 ? 'bookshelf' : _beforeChat;
    final base = chat ? previous : _currentTab;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth > 600;
        final rail = wide
            ? SafeArea(
                bottom: false,
                child: FilledContainer(
                  margin: const EdgeInsets.all(16),
                  color: colors.surfaceContainer,
                  radius: 20,
                  child: SafeArea(
                    child: NavigationRail(
                      scrollable: true,
                      leading: InkWell(
                        onTap: () => openAboutDialog(),
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: Image.asset(
                            width: 32,
                            height: 32,
                            'assets/icon/Anx-logo-tined.png',
                            color: Theme.of(context).colorScheme.secondary,
                          ),
                        ),
                      ),
                      groupAlignment: 1,
                      extended: false,
                      selectedIndex: currentIndex,
                      onDestinationSelected: onBottomTap,
                      destinations: [
                        for (final (_, icon, label) in items)
                          NavigationRailDestination(
                              icon: Icon(icon), label: Text(label))
                      ],
                      labelType: NavigationRailLabelType.all,
                      backgroundColor: Colors.transparent,
                    ),
                  ),
                ),
              )
            : null;
        final reduced = MediaQuery.disableAnimationsOf(context);
        Widget pages(ScrollController? controller) {
          return Stack(fit: StackFit.expand, children: [
            if (!chat || !wide)
              switch (base) {
                'bookshelf' => Column(children: [
                    Expanded(child: BookshelfPage(controller: controller)),
                    if (InitializationCheck.status == VersionCheckType.updated)
                      const _UpdateBanner(),
                  ]),
                'statistics' => StatisticPage(controller: controller),
                'settings' => SettingsPage(controller: controller),
                _ => const SizedBox.shrink(),
              },
            if (_visited.contains('notes') && navigation.notes)
              Visibility(
                visible: base == 'notes',
                maintainState: true,
                child: NotesPage(controller: _controller('notes')),
              ),
          ]);
        }

        final frame = MobileHomeFrame(
          controller: _controller(base),
          autoHide: !wide && navigation.autoHide,
          showNavigation: !wide,
          destinations: destinations,
          selected: indexOf(base),
          onSelect: onBottomTap,
          body: pages,
        );

        final content = Stack(fit: StackFit.expand, children: [
          Offstage(
            offstage: chat && wide,
            child: TickerMode(
              enabled: !chat,
              child: ExcludeFocus(
                excluding: chat,
                child: ExcludeSemantics(
                    excluding: chat,
                    child: IgnorePointer(ignoring: chat, child: frame)),
              ),
            ),
          ),
          if (_visited.contains('ai') && navigation.ai)
            TweenAnimationBuilder<double>(
              key: const ValueKey('home-ai'),
              tween: Tween(begin: 0, end: chat ? 1 : 0),
              duration: reduced || wide
                  ? Duration.zero
                  : const Duration(milliseconds: 200),
              curve: Curves.easeOutCubic,
              builder: (context, progress, child) {
                if (wide || reduced) progress = chat ? 1 : 0;
                return Offstage(
                  offstage: progress == 0,
                  child: IgnorePointer(
                    ignoring: !chat,
                    child: FractionalTranslation(
                      translation: Offset(0, 1 - progress),
                      child: child,
                    ),
                  ),
                );
              },
              child: TickerMode(
                enabled: chat,
                child: ExcludeFocus(
                  excluding: !chat,
                  child: Material(
                    color: Theme.of(context).scaffoldBackgroundColor,
                    child: AiChatStream(showBackButton: !wide),
                  ),
                ),
              ),
            ),
        ]);

        return PopScope(
          canPop: !chat || wide || ModalRoute.canPopOf(context) == true,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && chat && !wide) select(previous);
          },
          child: Material(
            color: Theme.of(context).scaffoldBackgroundColor,
            child: Row(children: [
              if (rail != null) rail,
              Expanded(key: const ValueKey('home-content'), child: content),
            ]),
          ),
        );
      },
    );
  }
}

class _UpdateBanner extends StatelessWidget {
  const _UpdateBanner();

  @override
  Widget build(BuildContext context) {
    final version = InitializationCheck.currentVersion!.split('+').first;
    return Material(
      color: Theme.of(context).colorScheme.secondaryContainer,
      child: SafeArea(
        top: false,
        child: Row(children: [
          Expanded(
            child: TextButton.icon(
              onPressed: () => showChangelog(context),
              icon: const Icon(Icons.new_releases_outlined),
              label: Text('${L10n.of(context).whatsNew} · $version',
                  maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ),
          const CloseButton(onPressed: InitializationCheck.acknowledge),
        ]),
      ),
    );
  }
}

/// The outer frame owns system insets. Never pass the status bar padding
/// into NavigationBar's own SafeArea.
class MobileHomeFrame extends StatefulWidget {
  const MobileHomeFrame(
      {super.key,
      this.controller,
      this.showNavigation = true,
      required this.autoHide,
      required this.destinations,
      required this.selected,
      required this.onSelect,
      required this.body});
  final ScrollController? controller;
  final bool showNavigation;
  final bool autoHide;
  final List<NavigationDestination> destinations;
  final int selected;
  final ValueChanged<int> onSelect;
  final Widget Function(ScrollController?) body;

  @override
  State<MobileHomeFrame> createState() => _MobileHomeFrameState();
}

class _MobileHomeFrameState extends State<MobileHomeFrame> {
  ScrollController get _controller => widget.controller ?? _localController;
  late final ScrollController _localController = ScrollController(
    onDetach: (_) => WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_controller.hasClients) _showBar();
    }),
  );
  bool _hidden = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onScroll);
  }

  void _showBar() {
    if (_hidden) setState(() => _hidden = false);
  }

  void _onScroll() {
    if (!widget.autoHide || _controller.positions.length != 1) return;
    final position = _controller.position;
    if (position.extentBefore <= 0 ||
        position.userScrollDirection == ScrollDirection.forward) {
      _showBar();
    } else if (!_hidden &&
        position.userScrollDirection == ScrollDirection.reverse &&
        position.extentBefore > 24 &&
        position.maxScrollExtent >
            100 + MediaQuery.of(context).padding.bottom) {
      setState(() => _hidden = true);
    }
  }

  @override
  void didUpdateWidget(MobileHomeFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller != oldWidget.controller) {
      (oldWidget.controller ?? _localController).removeListener(_onScroll);
      _controller.addListener(_onScroll);
    }
    if (!widget.autoHide || oldWidget.selected != widget.selected) {
      _hidden = false;
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_onScroll);
    _localController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final reduced = MediaQuery.disableAnimationsOf(context) || Prefs().eInkMode;
    final bar = MediaQuery.removePadding(
      context: context,
      removeTop: true,
      removeBottom: true,
      removeLeft: true,
      removeRight: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surfaceContainer,
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: colors.outlineVariant),
        ),
        child: NavigationBar(
          height: 66,
          backgroundColor: Colors.transparent,
          elevation: 0,
          indicatorColor: colors.primaryContainer,
          labelTextStyle: WidgetStateProperty.resolveWith((states) => TextStyle(
              fontSize: 12,
              color: states.contains(WidgetState.selected)
                  ? colors.primary
                  : colors.onSurfaceVariant,
              fontWeight: states.contains(WidgetState.selected)
                  ? FontWeight.w600
                  : FontWeight.normal)),
          animationDuration:
              reduced ? Duration.zero : const Duration(milliseconds: 180),
          selectedIndex: widget.selected,
          onDestinationSelected: widget.onSelect,
          destinations: widget.destinations,
        ),
      ),
    );
    final navigation = SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
        child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: bar,
            )),
      ),
    );
    // Reserve room when visible, so scrolling back cannot cover the last row.
    return Scaffold(
      body: NotificationListener<ScrollMetricsNotification>(
        onNotification: (event) {
          if (event.depth == 0 &&
              event.metrics.axis == Axis.vertical &&
              event.metrics.extentBefore == 0 &&
              _controller.positions.length == 1 &&
              _controller.position.extentBefore == 0) {
            _showBar();
          }
          return false;
        },
        child: widget.body(_controller),
      ),
      floatingActionButtonAnimator:
          reduced ? FloatingActionButtonAnimator.noAnimation : null,
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: !_hidden
          ? null
          : IconButton.filled(
              tooltip: L10n.of(context).appearanceScrollToTop,
              icon: const Icon(Icons.arrow_upward_rounded),
              onPressed: () {
                _showBar();
                if (!_controller.hasClients) return;
                final top = _controller.position.minScrollExtent;
                if (reduced) {
                  _controller.jumpTo(top);
                } else {
                  _controller.animateTo(top,
                      duration: const Duration(milliseconds: 180),
                      curve: Curves.easeOut);
                }
              },
            ),
      bottomNavigationBar: !widget.showNavigation
          ? null
          : TweenAnimationBuilder<double>(
              key: ValueKey(reduced),
              duration:
                  reduced ? Duration.zero : const Duration(milliseconds: 140),
              curve: Curves.easeOut,
              tween: Tween(end: _hidden ? 0 : 1),
              builder: (context, fraction, child) => fraction == 0
                  ? const SizedBox.shrink()
                  : ClipRect(
                      child: Align(
                        alignment: Alignment.topCenter,
                        heightFactor: fraction,
                        child: child,
                      ),
                    ),
              child: navigation,
            ),
    );
  }
}
