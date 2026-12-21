import 'package:anx_reader/service/book.dart' show repairMissingCovers;
import 'package:anx_reader/utils/anx_ui.dart';
import 'dart:async';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/home_page/ai_page.dart';
import 'package:anx_reader/service/initialization_check.dart';
import 'package:anx_reader/page/home_page/bookshelf_page.dart';
import 'package:anx_reader/page/home_page/notes_page.dart';
import 'package:anx_reader/page/home_page/settings_page.dart';
import 'package:anx_reader/page/home_page/statistics_page.dart';
import 'package:anx_reader/service/receive_file/receive_share.dart';
import 'package:anx_reader/service/vibration_service.dart';
import 'package:anx_reader/utils/app_version.dart';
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
import 'package:flutter/cupertino.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:provider/provider.dart' show SelectContext;
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:url_launcher/url_launcher.dart';

WebViewEnvironment? webViewEnvironment;
bool webView2Missing = false;

// Neither receiving the launch intent nor checking WebView2 requires WebDAV.
StreamSubscription<dynamic>? startHomeServices(
  WidgetRef ref, {
  required AnxPlatformEnum platform,
}) {
  Future<void> sync() async {
    try {
      final service = ref.read(syncProvider.notifier);
      await service.init();
      if (!ref.context.mounted || !Prefs().webdavStatus) return;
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

  if (Prefs().webdavStatus) unawaited(sync());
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
    showWebView2Install();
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

void showWebView2Install() {
  SmartDialog.show(
    builder: (context) => AlertDialog(
      scrollable: true,
      title: const Icon(Icons.info_outline),
      content: Text(L10n.of(context).webview2NotInstalled),
      actions: [
        TextButton(
          onPressed: () => SmartDialog.dismiss(),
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
  String _currentTab = 'bookshelf';

  bool? _expanded;
  StreamSubscription<dynamic>? _shares;

  @override
  void dispose() {
    _shares?.cancel();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => initAnx());
  }

  Future<void> _showDbUpdatedDialog(int oldVersion) async {
    final version = (await getAppVersion()).split('+').first;
    if (!mounted) return;
    DBHelper.upgradedFrom = null;
    SmartDialog.show(
      clickMaskDismiss: false,
      builder: (context) => AlertDialog(
        title: Text(L10n.of(context).commonAttention),
        scrollable: true,
        content: Text(L10n.of(context)
            .libraryUpgradeNotice(currentDbVersion, oldVersion, version)),
        actions: [
          TextButton(
            onPressed: () {
              SmartDialog.dismiss();
            },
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
    checkUpdate(false);
    InitializationCheck.check();
    _shares ??= startHomeServices(ref, platform: AnxPlatform.type);
    loadDefaultFont();

    final upgradedFrom = DBHelper.upgradedFrom;
    if (upgradedFrom != null) unawaited(_showDbUpdatedDialog(upgradedFrom));
  }

  @override
  Widget build(BuildContext context) {
    final navigation = context.select((Prefs p) => (
          statistics: p.bottomNavigatorShowStatistics,
          ai: p.bottomNavigatorShowAI && EnvVar.enableAIFeature,
          notes: p.bottomNavigatorShowNote,
          autoHide: p.autoHideBottomBar,
        ));
    List<Map<String, dynamic>> navBarItems = [
      {
        'icon': Icons.auto_stories_outlined,
        'label': L10n.of(context).navBarBookshelf,
        'identifier': 'bookshelf'
      },
      if (navigation.statistics)
        {
          'icon': Icons.bar_chart_rounded,
          'label': L10n.of(context).navBarStatistics,
          'identifier': 'statistics'
        },
      if (navigation.ai)
        {
          'icon': Icons.auto_awesome_outlined,
          'label': L10n.of(context).navBarAI,
          'identifier': 'ai'
        },
      if (navigation.notes)
        {
          'icon': Icons.sticky_note_2_outlined,
          'label': L10n.of(context).navBarNotes,
          'identifier': 'notes'
        },
      {
        'icon': Icons.settings_outlined,
        'label': L10n.of(context).navBarSettings,
        'identifier': 'settings'
      },
    ];

    int currentIndex = navBarItems
        .indexWhere((element) => element['identifier'] == _currentTab);
    if (currentIndex == -1) {
      currentIndex = 0;
      _currentTab = 'bookshelf';
    }

    Widget pages(
      int index,
      ScrollController? controller,
    ) {
      final page = [
        BookshelfPage(controller: controller),
        if (navigation.statistics) StatisticPage(controller: controller),
        if (navigation.ai) const AiChatStream(),
        if (navigation.notes) NotesPage(controller: controller),
        SettingsPage(controller: controller),
      ];
      return page[index];
    }

    void onBottomTap(int index, bool fromRail) {
      VibrationService.heavy();
      if (navBarItems[index]['identifier'] == 'ai' && !fromRail) {
        showCupertinoSheet(
            context: context, builder: (context) => const AiPage());
        return;
      }
      setState(() {
        _currentTab = navBarItems[index]['identifier'];
      });
    }

    List<NavigationRailDestination> railBarItems = navBarItems.map((item) {
      return NavigationRailDestination(
        icon: Icon(item['icon'] as IconData),
        label: Text(item['label'] as String),
      );
    }).toList();

    final colors = Theme.of(context).colorScheme;
    final destinations = navBarItems
        .map((item) => NavigationDestination(
              icon: Icon(item['icon'] as IconData,
                  size: AnxUi.navigationIcon, color: colors.onSurfaceVariant),
              selectedIcon: Icon(item['icon'] as IconData,
                  size: AnxUi.navigationIcon, color: colors.onPrimaryContainer),
              label: item['label'] as String,
            ))
        .toList();

    return LayoutBuilder(
      builder: (context, constraints) {
        _expanded ??= constraints.maxWidth > 1000;
        if (constraints.maxWidth > 600) {
          return Scaffold(
            extendBody: true,
            body: Row(
              children: [
                SafeArea(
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
                        onDestinationSelected: (int index) =>
                            onBottomTap(index, true),
                        destinations: railBarItems,
                        labelType: NavigationRailLabelType.all,
                        backgroundColor: Colors.transparent,
                        // elevation: 0,
                      ),
                    ),
                  ),
                ),
                Expanded(child: pages(currentIndex, null)),
              ],
            ),
          );
        } else {
          if (navBarItems[currentIndex]['identifier'] == 'ai') {
            currentIndex = 0;
          }
          return MobileHomeFrame(
            autoHide: navigation.autoHide,
            destinations: destinations,
            selected: currentIndex,
            onSelect: (index) => onBottomTap(index, false),
            body: (controller) => pages(currentIndex, controller),
          );
        }
      },
    );
  }
}

/// The outer frame owns system insets. Never pass the status bar padding
/// into NavigationBar's own SafeArea.
class MobileHomeFrame extends StatefulWidget {
  const MobileHomeFrame(
      {super.key,
      required this.autoHide,
      required this.destinations,
      required this.selected,
      required this.onSelect,
      required this.body});
  final bool autoHide;
  final List<NavigationDestination> destinations;
  final int selected;
  final ValueChanged<int> onSelect;
  final Widget Function(ScrollController?) body;

  @override
  State<MobileHomeFrame> createState() => _MobileHomeFrameState();
}

class _MobileHomeFrameState extends State<MobileHomeFrame> {
  late final ScrollController _controller = ScrollController(
    onDetach: (_) => WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_controller.hasClients) _showBar();
    }),
  )..addListener(_onScroll);
  bool _hidden = false;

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
    if (!widget.autoHide || oldWidget.selected != widget.selected) {
      _hidden = false;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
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
          animationDuration: Prefs().eInkMode
              ? Duration.zero
              : const Duration(milliseconds: 180),
          selectedIndex: widget.selected,
          onDestinationSelected: widget.onSelect,
          destinations: widget.destinations,
        ),
      ),
    );
    final navigation = _hidden
        ? const SizedBox.shrink()
        : SafeArea(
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
              event.metrics.extentBefore == 0) {
            _showBar();
          }
          return false;
        },
        child: widget.body(_controller),
      ),
      floatingActionButtonAnimator:
          Prefs().eInkMode ? FloatingActionButtonAnimator.noAnimation : null,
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
                if (Prefs().eInkMode) {
                  _controller.jumpTo(top);
                } else {
                  _controller.animateTo(top,
                      duration: const Duration(milliseconds: 180),
                      curve: Curves.easeOut);
                }
              },
            ),
      bottomNavigationBar: Prefs().eInkMode
          ? navigation
          : AnimatedSize(
              duration: const Duration(milliseconds: 140),
              alignment: Alignment.topCenter,
              child: navigation,
            ),
    );
  }
}
