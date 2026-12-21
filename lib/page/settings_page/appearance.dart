import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/common/anx_segmented_button.dart';
import 'package:anx_reader/widgets/settings/settings_title.dart';
import 'package:anx_reader/widgets/settings/simple_dialog.dart';
import 'package:anx_reader/widgets/settings/theme_mode.dart';
import 'package:flutter/material.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart';
import 'package:provider/provider.dart';
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/enums/bookshelf_folder_style.dart';

List<Map<String, String>> languageOptions(BuildContext context) => [
      {L10n.of(context).settingsLanguageFollowSystem: 'System'},
      {'English': 'en'},
      {'简体中文': 'zh-CN'},
      {'繁體中文': 'zh-TW'},
      {'文言文': 'zh-LZH'},
      {'Türkçe': 'tr'},
      {'Deutsch': 'de'},
      {'العربية': 'ar'},
      {'Русский': 'ru'},
      {'Français': 'fr'},
      {'Español': 'es'},
      {'Italiano': 'it'},
      {'Português': 'pt'},
      {'日本語': 'ja'},
      {'한국어': 'ko'},
      {'Română': 'ro'},
    ];

class AppearanceSetting extends StatefulWidget {
  const AppearanceSetting({super.key});

  @override
  State<AppearanceSetting> createState() => _AppearanceSettingState();
}

class _AppearanceSettingState extends State<AppearanceSetting> {
  @override
  Widget build(BuildContext context) {
    final prefs = context.watch<Prefs>();
    final l10n = L10n.of(context);
    final options = languageOptions(context);
    final languageSubtitle = options
        .firstWhere(
          (option) => option.values.first == prefs.locale?.toLanguageTag(),
          orElse: () => options.first,
        )
        .keys
        .first;

    return settingsSections(
      sections: [
        SettingsSection(
          title: Text(L10n.of(context).settingsAppearanceTheme),
          tiles: [
            const CustomSettingsTile(child: EInkModeTile()),
            if (!prefs.eInkMode) ...[
              const CustomSettingsTile(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: ChangeThemeMode(),
                ),
              ),
              const CustomSettingsTile(child: PalettePicker()),
            ],
            SettingsTile.switchTile(
              enabled: !prefs.eInkMode,
              title: Text(l10n.uiPureBlack),
              leading: const Icon(Icons.brightness_2),
              initialValue: Prefs().trueDarkMode,
              onToggle: (bool value) {
                setState(() {
                  Prefs().trueDarkMode = value;
                });
              },
            ),
          ],
        ),
        SettingsSection(
            title: Text(L10n.of(context).settingsAppearanceDisplay),
            tiles: [
              SettingsTile.navigation(
                  title: Text(L10n.of(context).settingsAppearanceLanguage),
                  value: Text(languageSubtitle),
                  leading: const Icon(Icons.language),
                  onPressed: (context) {
                    showLanguagePickerDialog(context);
                  }),
              SettingsTile.switchTile(
                title:
                    Text(L10n.of(context).settingsAppearanceOpenBookAnimation),
                leading: const Icon(Icons.animation),
                enabled: !prefs.eInkMode,
                initialValue: !prefs.eInkMode && prefs.openBookAnimation,
                onToggle: (bool value) {
                  setState(() {
                    Prefs().openBookAnimation = value;
                  });
                },
              ),
              SettingsTile.switchTile(
                title: Text(L10n.of(context).settingsAdvancedAutoHideBottomBar),
                leading: const Icon(Icons.vertical_align_bottom),
                initialValue: Prefs().autoHideBottomBar,
                onToggle: (value) {
                  Prefs().autoHideBottomBar = value;
                  setState(() {});
                },
              ),
              SettingsTile.switchTile(
                title: Text(L10n.of(context).reduceVibrationFeedback),
                leading: const Icon(Icons.vibration),
                initialValue: Prefs().reduceVibrationFeedback,
                onToggle: (bool value) {
                  setState(() {
                    Prefs().reduceVibrationFeedback = value;
                  });
                },
              ),
              SettingsTile.switchTile(
                title: Text(L10n.of(context).readingPageShowActionLabels),
                leading: const Icon(Icons.subtitles_outlined),
                initialValue: Prefs().showActionLabels,
                onToggle: (bool value) {
                  setState(() {
                    Prefs().showActionLabels = value;
                  });
                },
                description:
                    Text(L10n.of(context).readingPageShowActionLabelsTips),
              ),
            ]),
        SettingsSection(
            title: Text(L10n.of(context).settingsBookshelfCover),
            tiles: [
              CustomSettingsTile(
                child: ListTile(
                  title: Text(l10n.uiLayout),
                  subtitle: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: AnxSegmentedButton<bool>(
                      segments: [
                        SegmentButtonItem(
                            label: l10n.uiCovers,
                            value: false,
                            icon: const Icon(Icons.grid_view_rounded)),
                        SegmentButtonItem(
                            label: l10n.uiList,
                            value: true,
                            icon: const Icon(Icons.view_list_outlined)),
                      ],
                      selected: {prefs.bookshelfListView},
                      showSelectedIcon: false,
                      onSelectionChanged: (v) =>
                          prefs.bookshelfListView = v.single,
                    ),
                  ),
                ),
              ),
              CustomSettingsTile(
                  child: ListTile(
                title: Text(L10n.of(context).settingsBookshelfCoverWidth),
                subtitle: Row(
                  children: [
                    Text(Prefs().bookCoverWidth.toStringAsFixed(0)),
                    Expanded(
                      child: Slider(
                        value: Prefs().bookCoverWidth,
                        onChanged: (value) {
                          setState(() {
                            Prefs().bookCoverWidth = value;
                          });
                        },
                        max: 260,
                        min: 80,
                        divisions: 18,
                      ),
                    ),
                  ],
                ),
              )),
              CustomSettingsTile(
                  child: ListTile(
                title: Text(L10n.of(context).settingsBookshelfFolderStyle),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: AnxSegmentedButton<BookshelfFolderStyle>(
                    segments: [
                      SegmentButtonItem(
                        label: L10n.of(context)
                            .settingsBookshelfFolderStyleOverlap,
                        value: BookshelfFolderStyle.stacked,
                        icon: Icon(Icons.layers),
                      ),
                      SegmentButtonItem(
                        label:
                            L10n.of(context).settingsBookshelfFolderStyleGrid,
                        value: BookshelfFolderStyle.grid2x2,
                        icon: Icon(Icons.grid_view),
                      ),
                    ],
                    selected: {Prefs().bookshelfFolderStyle},
                    onSelectionChanged: (value) {
                      setState(() {
                        Prefs().bookshelfFolderStyle = value.first;
                      });
                    },
                  ),
                ),
              )),
              SettingsTile.switchTile(
                title: Text(
                    L10n.of(context).settingsBookshelfDefaultCoverShowTitle),
                leading: const Icon(Icons.title),
                initialValue: Prefs().showBookTitleOnDefaultCover,
                onToggle: (bool value) {
                  setState(() {
                    Prefs().showBookTitleOnDefaultCover = value;
                  });
                },
              ),
              SettingsTile.switchTile(
                title: Text(
                    L10n.of(context).settingsBookshelfDefaultCoverShowAuthor),
                leading: const Icon(Icons.person),
                initialValue: Prefs().showAuthorOnDefaultCover,
                onToggle: (bool value) {
                  setState(() {
                    Prefs().showAuthorOnDefaultCover = value;
                  });
                },
              ),
              if (!prefs.showBookTitleOnDefaultCover &&
                  !prefs.showAuthorOnDefaultCover)
                CustomSettingsTile(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    child: Row(children: [
                      SizedBox(
                        width: 48,
                        height: 68,
                        child: GeneratedBookCover(
                            title: l10n.bookshelfTitle,
                            author: l10n.bookshelfAuthor),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                          child: Text(l10n.appearanceCoverNoText,
                              style: Theme.of(context).textTheme.bodySmall)),
                    ]),
                  ),
                ),
            ]),
        SettingsSection(
          title: Text(L10n.of(context).settingsAppearanceBottomNavigatorShow),
          tiles: [
            CustomSettingsTile(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Text(l10n.appearanceNavigationHint,
                    style: Theme.of(context).textTheme.bodySmall),
              ),
            ),
            if (EnvVar.enableAIFeature)
              SettingsTile.switchTile(
                title: Text(L10n.of(context).navBarAI),
                initialValue: Prefs().bottomNavigatorShowAI,
                onToggle: (bool value) {
                  setState(() {
                    Prefs().bottomNavigatorShowAI = value;
                  });
                },
              ),
            SettingsTile.switchTile(
              title: Text(L10n.of(context).navBarStatistics),
              initialValue: Prefs().bottomNavigatorShowStatistics,
              onToggle: (bool value) {
                setState(() {
                  Prefs().bottomNavigatorShowStatistics = value;
                });
              },
            ),
            SettingsTile.switchTile(
              title: Text(L10n.of(context).navBarNotes),
              initialValue: Prefs().bottomNavigatorShowNote,
              onToggle: (bool value) {
                setState(() {
                  Prefs().bottomNavigatorShowNote = value;
                });
              },
            ),
          ],
        ),
      ],
    );
  }
}

void showLanguagePickerDialog(BuildContext context) {
  final title = L10n.of(context).settingsAppearanceLanguage;
  final saveToPrefs = Prefs().saveLocaleToPrefs;

  final children = languageOptions(context).map((e) {
    final key = e.keys.first;
    final value = e[key]!;
    return dialogOption(key, value, saveToPrefs);
  }).toList();
  showSimpleDialog(title, saveToPrefs, children);
}

class EInkModeTile extends StatelessWidget {
  const EInkModeTile({super.key});

  @override
  Widget build(BuildContext context) {
    final prefs = context.watch<Prefs>();
    final t = L10n.of(context);
    return SettingsTile.switchTile(
      title: Text(t.eInkMode),
      leading: const Icon(Icons.contrast),
      initialValue: prefs.eInkMode,
      description: Text(!prefs.eInkMode && !prefs.openBookAnimation
          ? t.appearanceAnimationOff
          : t.optimizedForEInkDisplays),
      onToggle: (value) => prefs.eInkMode = value,
    );
  }
}

Future<void> showColorPickerDialog(BuildContext context) async {
  final prefs = context.read<Prefs>();
  final color = ValueNotifier(prefs.themeColor);
  final t = L10n.of(context);
  final picked = await showDialog<Color>(
    context: context,
    builder: (context) => AlertDialog(
      insetPadding: const EdgeInsets.all(16),
      scrollable: true,
      title: Text(t.settingsAppearanceThemeColor),
      content: SizedBox(
        width: 300,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ColorPicker(
            pickerColor: color.value,
            onColorChanged: (c) => color.value = c,
            enableAlpha: false,
            displayThumbColor: true,
            pickerAreaHeightPercent: 0.6,
            portraitOnly: true,
          ),
          ValueListenableBuilder<Color>(
            valueListenable: color,
            builder: (context, seed, _) => Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final mode in [Brightness.light, Brightness.dark])
                  Expanded(
                      child: _ColorPreview(
                    colors: ReaderPalette.scheme(seed, mode,
                        oled: prefs.trueDarkMode),
                  )),
              ],
            ),
          ),
        ]),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t.commonCancel)),
        TextButton(
            onPressed: () => Navigator.pop(context, color.value),
            child: Text(t.commonOk)),
      ],
    ),
  );
  color.dispose();
  if (picked != null) await prefs.saveThemeToPrefs(picked.toARGB32());
}

class _ColorPreview extends StatelessWidget {
  const _ColorPreview({required this.colors});
  final ColorScheme colors;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    return ColoredBox(
      color: colors.surface,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(
              colors.brightness == Brightness.light
                  ? t.settingsLightMode
                  : t.settingsDarkMode,
              style: TextStyle(
                  color: colors.primary, fontWeight: FontWeight.w600)),
          Text(t.bookshelfTitle, style: TextStyle(color: colors.onSurface)),
          Text(t.bookshelfAuthor,
              style: TextStyle(color: colors.onSurfaceVariant)),
        ]),
      ),
    );
  }
}

class PalettePicker extends StatelessWidget {
  const PalettePicker({super.key});

  @override
  Widget build(BuildContext context) {
    final prefs = context.watch<Prefs>();
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final seed = prefs.themeColor.toARGB32();
    final custom = !ReaderPalette.values.any((p) => p.seed == seed);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.settingsAppearanceThemeColor,
              style: theme.textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(l10n.uiThemeHint,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final preset in ReaderPalette.values)
                ChoiceChip(
                  showCheckmark: false,
                  selected: seed == preset.seed,
                  avatar: CircleAvatar(
                    backgroundColor: Color(theme.brightness == Brightness.dark
                        ? preset.nightPrimary
                        : preset.seed),
                    child: seed == preset.seed
                        ? Icon(Icons.check,
                            size: 14, color: theme.colorScheme.onPrimary)
                        : null,
                  ),
                  label: Text(preset.label(l10n)),
                  onSelected: (_) => prefs.saveThemeToPrefs(preset.seed),
                ),
              ChoiceChip(
                avatar: const Icon(Icons.color_lens_outlined, size: 18),
                selected: custom,
                label: Text(l10n.uiCustom),
                onSelected: (_) => showColorPickerDialog(context),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
