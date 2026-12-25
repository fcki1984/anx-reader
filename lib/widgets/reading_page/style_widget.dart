import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/page/settings_page/subpage/fonts.dart';
import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:anx_reader/service/font.dart';
import 'package:anx_reader/utils/font_parser.dart';
import 'package:anx_reader/widgets/reading_page/book_style_sliders.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/more_settings.dart';
import 'package:anx_reader/widgets/reading_page/widget_title.dart';
import 'package:anx_reader/widgets/reading_page/widgets/color_pairs.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/widgets/reading_page/widgets/bgimg_selector.dart';
import 'package:flutter/material.dart';

enum PageTurn {
  noAnimation,
  slide,
  curl,
  scroll;

  String getLabel(BuildContext context) {
    switch (this) {
      case PageTurn.noAnimation:
        return L10n.of(context).noAnimation;
      case PageTurn.slide:
        return L10n.of(context).slide;
      case PageTurn.curl:
        return L10n.of(context).pageTurnCurl;
      case PageTurn.scroll:
        return L10n.of(context).scroll;
    }
  }
}

class StyleWidget extends StatefulWidget {
  const StyleWidget({
    super.key,
    required this.themes,
    required this.epubPlayerKey,
    required this.setCurrentPage,
    required this.hideAppBarAndBottomBar,
  });

  final List<ReadTheme> themes;
  final GlobalKey<EpubPlayerState> epubPlayerKey;
  final Function setCurrentPage;
  final Function hideAppBarAndBottomBar;

  @override
  StyleWidgetState createState() => StyleWidgetState();
}

class StyleWidgetState extends State<StyleWidget> {
  List<FontModel>? _localFonts;
  String? _localFontsLocale;

  List<FontModel> _loadLocalFonts(String localeKey) {
    if (_localFonts != null && _localFontsLocale == localeKey) {
      return _localFonts!;
    }
    _localFontsLocale = localeKey;
    _localFonts = [
      for (final element in listLocalFontFiles())
        () {
          final fileName = element.path.split(Platform.pathSeparator).last;
          return FontModel(
            label: getFontNameFromFile(element),
            name: FontModel.cssFamilyForFileName(fileName),
            path: Server().fontUrl(fileName),
          );
        }(),
    ];
    return _localFonts!;
  }

  void _invalidateLocalFonts() {
    _localFonts = null;
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16.0),
      child: Column(
        children: [
          widgetTitle(L10n.of(context).readingPageStyle, ReadingSettings.theme),
          sliders(),
          const SizedBox(height: 10),
          fontAndPageTurn(),
          const Divider(),
          Row(
            children: [
              Expanded(child: themeSelector()),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                onPressed: () {
                  widget.setCurrentPage(BgimgSelector(themes: widget.themes));
                },
                icon: const Icon(Icons.arrow_forward_ios),
                iconAlignment: IconAlignment.end,
                label: Text(L10n.of(context).readingPageStyleBackground),
              )
            ],
          ),
        ],
      ),
    );
  }

  List<FontModel> fonts() {
    List<FontModel> fontList = [
      FontModel(
        label: L10n.of(context).downloadFonts,
        name: 'download',
        path: 'download',
      ),
      FontModel(
        label: L10n.of(context).addNewFont,
        name: 'newFont',
        path: 'newFount',
      ),
      FontModel(
        label: L10n.of(context).followBook,
        name: 'book',
        path: 'book',
      ),
      FontModel(
        label: L10n.of(context).systemFont,
        name: 'system',
        path: 'system',
      ),
    ];

    final localeKey =
        Prefs().locale?.languageCode ?? Platform.localeName.split('_').first;
    fontList.addAll(_loadLocalFonts(localeKey));

    return fontList;
  }

  Widget fontAndPageTurn() {
    final availableFonts = fonts();
    final savedFont = Prefs().font;
    FontModel font = availableFonts.firstWhere(
      (element) =>
          element.litePath == savedFont.litePath ||
          element.name == savedFont.name,
      orElse: () => FontModel(
        label: L10n.of(context).followBook,
        name: 'book',
        path: 'book',
      ),
    );

    Widget? leadingIcon(String name) {
      if (name == 'download') {
        return const Icon(Icons.download);
      } else if (name == 'newFont') {
        return const Icon(Icons.add);
      }
      return null;
    }

    return Row(children: [
      Expanded(
        child: DropdownMenu<PageTurn>(
          label: Text(L10n.of(context).readingPagePageTurningMethod),
          initialSelection: Prefs().pageTurnStyle,
          expandedInsets: const EdgeInsets.only(right: 5),
          inputDecorationTheme: InputDecorationTheme(
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(50),
            ),
          ),
          onSelected: (PageTurn? value) {
            if (value != null) {
              Prefs().pageTurnStyle = value;
              epubPlayerKey.currentState!.changePageTurnStyle(value);
            }
          },
          dropdownMenuEntries: PageTurn.values
              .where((e) => !Prefs().eInkMode || e != PageTurn.curl)
              .map((e) => DropdownMenuEntry(
                    value: e,
                    label: e.getLabel(context),
                  ))
              .toList(),
        ),
      ),
      Expanded(
        child: DropdownMenu<FontModel>(
          label: Text(L10n.of(context).font),
          expandedInsets: const EdgeInsets.only(left: 5),
          initialSelection: font,
          inputDecorationTheme: InputDecorationTheme(
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(50),
            ),
          ),
          onSelected: (FontModel? font) async {
            if (font == null) return;
            if (font.name == 'newFont') {
              widget.hideAppBarAndBottomBar(false);
              final imported = await importFont();
              if (imported.isNotEmpty) {
                final fileName =
                    imported.first.path.split(Platform.pathSeparator).last;
                final newlyImported = FontModel(
                  label: getFontNameFromFile(imported.first),
                  name: FontModel.cssFamilyForFileName(fileName),
                  path: Server().fontUrl(fileName),
                );
                Prefs().font = newlyImported;
                epubPlayerKey.currentState?.changeFont(newlyImported);
                _invalidateLocalFonts();
                if (mounted) {
                  setState(() {});
                }
              }
              return;
            } else if (font.name == 'download') {
              widget.hideAppBarAndBottomBar(false);
              await Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (context) => const FontsSettingPage()),
              );
              _invalidateLocalFonts();
              if (mounted) setState(() {});
              return;
            } else {
              Prefs().font = font;
              epubPlayerKey.currentState?.changeFont(font);
              if (mounted) {
                setState(() {});
              }
            }
          },
          dropdownMenuEntries: availableFonts
              .map((font) => DropdownMenuEntry(
                    value: font,
                    label: font.label,
                    leadingIcon: leadingIcon(font.name),
                  ))
              .toList(),
        ),
      ),
    ]);
  }

  Widget sliders() {
    return BookStyleSliders(
      group: StyleGroup.sizeSpacing,
      onChanged: (style) =>
          widget.epubPlayerKey.currentState?.changeStyle(style),
    );
  }

  Widget themeSelector() => ColorPairs(
      themes: widget.themes,
      onChanged: () =>
          widget.epubPlayerKey.currentState?.refreshReadingBackground());
}
