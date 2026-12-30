import 'package:anx_reader/page/book_player/comic/comic_reading_page.dart';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/iap_page.dart';
import 'package:anx_reader/page/settings_page/advanced.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/page/settings_page/appearance.dart';
import 'package:anx_reader/page/settings_page/developer/developer_options_page.dart';
import 'package:anx_reader/page/settings_page/embedding_settings.dart';
import 'package:anx_reader/page/settings_page/narrate.dart';
import 'package:anx_reader/page/settings_page/ocr.dart';
import 'package:anx_reader/page/settings_page/reading.dart';
import 'package:anx_reader/page/settings_page/settings_page.dart';
import 'package:anx_reader/page/settings_page/storege.dart';
import 'package:anx_reader/page/settings_page/sync.dart';
import 'package:anx_reader/page/settings_page/translate.dart';
import 'package:anx_reader/providers/iap.dart';
import 'package:anx_reader/service/iap/iap_service.dart';
import 'package:anx_reader/utils/anx_ui.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/widgets/settings/about.dart';
import 'package:anx_reader/widgets/settings/settings_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key, this.controller});

  final ScrollController? controller;

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  int selectedIndex = 0;

  // On Windows the same detail navigator stays mounted when the sidebar
  // disappears. Its page, editing state and scroll position travel together.
  final _details = GlobalKey<NavigatorState>();
  final _detailFocus = FocusNode(skipTraversal: true);
  final _categories = <int, FocusNode>{};
  final _detailStorage = PageStorageBucket();
  bool _detailOpen = false;
  bool _visible = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Theme.of(context).platform != TargetPlatform.windows) return;
    final visible = TickerMode.valuesOf(context).enabled;
    // The compact chat excludes the underlying page from keyboard focus.
    // On return let Escape reach the detail again, unless a control already
    // restored its own focus.
    if (!_visible && visible && _detailOpen) {
      FocusScope.of(context).autofocus(_detailFocus);
    }
    _visible = visible;
  }

  @override
  void dispose() {
    _detailFocus.dispose();
    for (final node in _categories.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _selectDesktop(int index) {
    final nav = _details.currentState;
    if (nav != null && nav.canPop()) {
      // A settings form can protect an unfinished edit. Never replace its
      // navigator or silently discard the guard when switching categories.
      nav.popUntil((route) =>
          route.isFirst || route.popDisposition != RoutePopDisposition.pop);
      if (nav.canPop()) {
        nav.maybePop();
        return;
      }
    }
    setState(() {
      selectedIndex = index;
      _detailOpen = true;
    });
    _detailFocus.requestFocus();
  }

  Widget _windowsLayout(BuildContext context, double width, Widget categories,
      String title, Widget sections) {
    final wide = width >= 760;
    if (wide) _detailOpen = true;

    void back() {
      final nav = _details.currentState;
      if (nav != null && nav.canPop()) {
        nav.maybePop();
        return;
      }
      void focusCategory() {
        if (!mounted) return;
        final target = _categories[selectedIndex];
        if (target == null || target.context == null) return;
        target.requestFocus();
        // Preserve the list offset if the row is already visible. Otherwise
        // reveal just the part clipped at the top or bottom of this pane.
        for (final edge in [
          ScrollPositionAlignmentPolicy.keepVisibleAtStart,
          ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        ]) {
          Scrollable.ensureVisible(target.context!, alignmentPolicy: edge);
        }
      }

      if (!wide && _detailOpen) {
        setState(() => _detailOpen = false);
        WidgetsBinding.instance.addPostFrameCallback((_) => focusCategory());
      } else {
        focusCategory();
      }
    }

    // The compact home chat can keep this page mounted underneath it. Its
    // own Back action must not change the setting the reader will return to.
    final active = _detailOpen && _visible;
    return PopScope(
        canPop: !active,
        onPopInvokedWithResult: (popped, _) {
          if (!popped && active) back();
        },
        child: WindowsSettingsHost(
          onBack: back,
          child: Row(children: [
            if (wide || !_detailOpen)
              SizedBox(
                width: wide ? (width * .27).clamp(240, 304) : width,
                child: Column(children: [
                  AppBar(
                    automaticallyImplyLeading: false,
                    centerTitle: false,
                    title: Text(L10n.of(context).navBarSettings),
                  ),
                  Expanded(child: categories),
                ]),
              ),
            if (wide) const VerticalDivider(thickness: 1, width: 1),
            if (_detailOpen)
              Expanded(
                key: const ValueKey('settings-detail-host'),
                child: Focus(
                  focusNode: _detailFocus,
                  child: Navigator(
                    key: _details,
                    onDidRemovePage: (_) {},
                    pages: [
                      MaterialPage<void>(
                        child: PageStorage(
                          bucket: _detailStorage,
                          child: ScaffoldMessenger(
                            key: ValueKey(selectedIndex),
                            child: SettingsPageBody(
                              key: PageStorageKey('settings-$selectedIndex'),
                              isMobile: false,
                              onBack: wide ? null : back,
                              title: title,
                              sections: sections,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ]),
        ));
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Prefs(),
      builder: (context, _) {
        final showDeveloperEntry = Prefs().developerOptionsEnabled;
        final desktop = Theme.of(context).platform == TargetPlatform.windows;
        return Scaffold(
          appBar: desktop
              ? null
              : AppBar(
                  automaticallyImplyLeading: false,
                  centerTitle: false,
                  title: Text(L10n.of(context).navBarSettings),
                ),
          body: LayoutBuilder(builder: (context, constraints) {
            List<Map<String, dynamic>> settings = [
              {
                "title": L10n.of(context).settingsAppearance,
                "icon": Icons.color_lens_outlined,
                "sections": const AppearanceSetting(),
                "subtitles": [
                  L10n.of(context).settingsAppearanceTheme,
                  L10n.of(context).settingsAppearanceDisplay,
                  L10n.of(context).settingsBookshelfCover,
                ],
              },
              {
                "title": L10n.of(context).settingsReading,
                "icon": Icons.menu_book_outlined,
                "sections": const ReadingSettings(),
                "subtitles": [
                  L10n.of(context).readingPageReading,
                  L10n.of(context).downloadFonts,
                  L10n.of(context).readingPageStyle,
                  L10n.of(context).readingPageOther,
                ],
              },
              {
                "title": L10n.of(context).comicReadingDefaults,
                "icon": Icons.view_carousel_outlined,
                "sections": const ComicDefaultsPage(),
                "subtitles": [
                  L10n.of(context).comicReadStrip,
                  L10n.of(context).comicWidth,
                ],
              },
              {
                "title": 'Anx Cloud',
                "icon": Icons.cloud_outlined,
                "sections": const SyncSetting(),
                "subtitles": [
                  L10n.of(context).cloudConnect,
                  L10n.of(context).exportAndImport,
                ],
              },
              {
                "title": L10n.of(context).settingsNarrate,
                "icon": Icons.headphones_outlined,
                "sections": const NarrateSettings(),
                "subtitles": [
                  L10n.of(context).settingsNarrateVoice,
                  L10n.of(context).settingsNarrateVoiceModel,
                ],
              },
              {
                "title": L10n.of(context).settingsTranslate,
                "icon": Icons.translate_outlined,
                "sections": const TranslateSetting(),
                "subtitles": [
                  L10n.of(context).settingsTranslate,
                ],
              },
              {
                "title": L10n.of(context).ocrSettingsTitle,
                "icon": Icons.document_scanner_outlined,
                "sections": const OcrSettings(),
                "subtitles": [
                  'RapidOCR',
                  'MinerU',
                  L10n.of(context).ocrSettingsCache,
                ],
              },
              if (EnvVar.enableAIFeature)
                {
                  "title": L10n.of(context).settingsAi,
                  "icon": Icons.auto_awesome_outlined,
                  "sections": const AISettings(),
                  "subtitles": [
                    L10n.of(context).settingsAiServices,
                    L10n.of(context).aiSkills,
                  ],
                },
              if (Platform.isAndroid || Platform.isWindows)
                {
                  "title": L10n.of(context).embeddingSettingsTitle,
                  "icon": Icons.manage_search_outlined,
                  "sections": const EmbeddingSettingsPage(embedded: true),
                  "subtitles": [
                    L10n.of(context).embeddingKeywords,
                    L10n.of(context).embeddingHybrid,
                  ],
                },
              {
                "title": L10n.of(context).storage,
                "icon": Icons.storage_outlined,
                "sections": const StorageSettings(),
                "subtitles": [
                  L10n.of(context).storageInfo,
                  L10n.of(context).storageDataFileDetails,
                ],
              },
              {
                "title": L10n.of(context).settingsAdvanced,
                "icon": Icons.shield_outlined,
                "sections": const AdvancedSetting(),
                "subtitles": [
                  L10n.of(context).chapterSplitting,
                  L10n.of(context).settingsAdvancedLog,
                  L10n.of(context).md5Management,
                  L10n.of(context).settingsAdvancedJavascript,
                  L10n.of(context).settingsAdvancedNetwork,
                ],
              },
            ];

            void setDetail(Widget detail, int id) {
              if (desktop) {
                _selectDesktop(id);
              } else {
                setState(() => selectedIndex = id);
              }
            }

            Widget settingsList(bool isMobile, bool showDeveloper) {
              final children = <Widget>[
                for (int index = 0; index < settings.length; index++)
                  SettingsPageBuilder(
                    focusNode: desktop
                        ? _categories.putIfAbsent(index, FocusNode.new)
                        : null,
                    isMobile: isMobile,
                    id: index,
                    selectedIndex: selectedIndex,
                    setDetail: setDetail,
                    icon: Icon(
                      settings[index]["icon"],
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    title: settings[index]["title"],
                    sections: settings[index]["sections"],
                    subTitles: settings[index]["subtitles"],
                  ),
                if (EnvVar.enableInAppPurchase)
                  ListTile(
                    title: Text(L10n.of(context).iapPageTitle),
                    leading: const Icon(Icons.star_outline),
                    subtitle: Text(ref.watch(iapProvider).maybeWhen(
                          data: (state) => state.status.title(context),
                          orElse: () => L10n.of(context).iapStatusUnknown,
                        )),
                    onTap: () {
                      Navigator.push(context,
                          settingsRoute(const IAPPage(), context: context));
                    },
                  ),
                if (showDeveloper)
                  ListTile(
                    leading: Icon(Icons.developer_mode,
                        color: Theme.of(context).colorScheme.primary),
                    title: Text(L10n.of(context).forkDeveloperOptions),
                    trailing: const Icon(Icons.chevron_right,
                        size: AnxUi.auxiliaryIcon),
                    onTap: () {
                      Navigator.push(
                        context,
                        settingsRoute(const DeveloperOptionsPage(),
                            context: context),
                      );
                    },
                  ),
                const About(leadingColor: true),
              ];

              if (desktop) {
                // All category targets stay available for keyboard focus,
                // even if the previously selected row is off screen.
                return SingleChildScrollView(
                  key: const PageStorageKey('home-settings'),
                  controller: widget.controller,
                  padding: const EdgeInsets.fromLTRB(10, 4, 10, 16),
                  child: Column(children: children),
                );
              }
              return ListView(
                key: const PageStorageKey('home-settings'),
                controller: widget.controller,
                padding: const EdgeInsets.only(bottom: 100),
                children: children,
              );
            }

            if (desktop) {
              return _windowsLayout(
                context,
                constraints.maxWidth,
                settingsList(false, showDeveloperEntry),
                settings[selectedIndex]["title"],
                settings[selectedIndex]["sections"],
              );
            }
            if (constraints.maxWidth > 600) {
              return Row(
                children: [
                  Expanded(
                    flex: 1,
                    child: settingsList(false, showDeveloperEntry),
                  ),
                  const VerticalDivider(thickness: 1, width: 1),
                  Expanded(
                    flex: 2,
                    child: ScaffoldMessenger(
                        key: ValueKey(selectedIndex),
                        child: SettingsPageBody(
                          isMobile: false,
                          title: settings[selectedIndex]["title"],
                          sections: settings[selectedIndex]["sections"],
                        )),
                  ),
                ],
              );
            } else {
              return settingsList(true, showDeveloperEntry);
            }
          }),
        );
      },
    );
  }
}
