import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/bgimg_theme_mode.dart';
import 'package:anx_reader/enums/bgimg_type.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:anx_reader/models/reading_paper.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:anx_reader/widgets/reading_page/widgets/color_pairs.dart';
import 'package:flutter/material.dart';

class PaperPicker extends StatelessWidget {
  const PaperPicker(
      {super.key,
      required this.themes,
      required this.onChanged,
      required this.onImageMode});
  final ValueChanged<bool> onImageMode;
  final List<ReadTheme> themes;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final prefs = Prefs();
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final appDark = theme.brightness == Brightness.dark;
    final paper = prefs.readingPaper;
    final dark = paper == null ? appDark : prefs.paperIsDark(appDark);
    final image = prefs.bgimg;
    final photo =
        image.type != BgimgType.none && !ReadingPaper.isTexture(image);
    final mode = prefs.autoAdjustReadingTheme
        ? null
        : image.selectedMode ?? BgimgThemeMode.day;

    void choose(ReadingPaper value) {
      final match = value.id == ReadingPaper.app;
      prefs.selectPaper(value,
          dark: match ? appDark : dark,
          automatic: match || paper == null || prefs.autoAdjustReadingTheme);
      onChanged();
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
              child: Text(l.paperManage, style: theme.textTheme.titleMedium)),
          Flexible(
              child: ChoiceChip(
            label: Text(l.paperMatch, softWrap: true),
            selected: paper?.id == ReadingPaper.app,
            onSelected: (_) => choose(ReadingPaper.match(prefs.themeColor)),
          )),
        ]),
        const SizedBox(height: 8),
        LayoutBuilder(builder: (context, box) {
          final count = box.maxWidth >= 450 ? 6 : 3;
          final width = (box.maxWidth - 8 * (count - 1)) / count;
          return Wrap(spacing: 8, runSpacing: 8, children: [
            for (final palette in ReaderPalette.values)
              _PaperSample(
                width: width,
                palette: palette,
                dark: dark,
                selected: paper?.id == palette.name,
                onSelected: () => choose(ReadingPaper.fixed(palette)),
              ),
          ]);
        }),
        if (paper != null) ...[
          const SizedBox(height: 12),
          Wrap(spacing: 6, runSpacing: 2, children: [
            for (final (value, label) in [
              (null, l.readingPageAuto),
              (BgimgThemeMode.day, l.readingPageStyleDayMode),
              (BgimgThemeMode.night, l.readingPageStyleNightMode),
            ])
              ChoiceChip(
                label: Text(label),
                showCheckmark: false,
                selected: value == mode,
                onSelected: (_) {
                  if (photo && value != null) {
                    onImageMode(value == BgimgThemeMode.night);
                    return;
                  }
                  prefs.selectPaper(paper,
                      automatic: value == null,
                      dark: value == null
                          ? appDark
                          : value == BgimgThemeMode.night,
                      image: photo && image.opacity > .3
                          ? image.copyWith(opacity: .3)
                          : image);
                  onChanged();
                },
              ),
          ]),
          if (paper.palette != null)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l.paperTexture),
              value: ReadingPaper.isTexture(image),
              onChanged: (enabled) {
                prefs.bgimg = (enabled ? paper.texture : ReadingPaper.plain)
                    .copyWith(
                        selectedMode: image.selectedMode,
                        blur: image.blur,
                        opacity: image.opacity);
                onChanged();
              },
            ),
        ],
        const SizedBox(height: 10),
        _ColorPreview(colors: prefs.effectiveReadTheme(appDark, themes)),
        const SizedBox(height: 10),
        Text(l.paperManual, style: theme.textTheme.titleSmall),
        Text(l.paperEditHint, style: theme.textTheme.bodySmall),
        ColorPairs(themes: themes, onChanged: onChanged),
      ]),
    );
  }
}

class _ColorPreview extends StatelessWidget {
  const _ColorPreview({required this.colors});
  final ReadTheme colors;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final paper = Color(int.parse(colors.backgroundColor, radix: 16));
    final ink = Color(int.parse(colors.textColor, radix: 16));
    final mark = Color(
        int.tryParse('40${Prefs().annotationColor}', radix: 16) ?? 0x4066CCFF);
    final wash = Color.lerp(paper, ink, .08)!;
    final translation = Color.lerp(paper, ink, .88)!;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration:
          BoxDecoration(color: paper, borderRadius: BorderRadius.circular(12)),
      child: DefaultTextStyle(
        style: TextStyle(color: ink, fontSize: 14),
        child: Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(l.readingPageOriginal),
              Text(l.contextMenuHighlight,
                  style: TextStyle(backgroundColor: mark)),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: BoxDecoration(
                    color: wash, borderRadius: BorderRadius.circular(6)),
                child: Text(l.parallelTranslation,
                    style: TextStyle(color: translation)),
              ),
              Text('“${l.aiQuoteContextTitle}”'),
            ]),
      ),
    );
  }
}

class _PaperSample extends StatelessWidget {
  const _PaperSample(
      {required this.width,
      required this.palette,
      required this.dark,
      required this.selected,
      required this.onSelected});
  final double width;
  final ReaderPalette palette;
  final bool dark;
  final bool selected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    final label = palette.label(L10n.of(context));
    final colors = palette.readingColors(dark);
    final ink = Color(colors.text);
    final accent = Color(dark ? palette.nightPrimary : palette.seed);
    final texture = ReadingPaper.fixed(palette).texture;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      excludeSemantics: true,
      child: InkWell(
        onTap: onSelected,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          width: width,
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
          decoration: BoxDecoration(
            color: Color(colors.paper),
            image: DecorationImage(
              image: ResizeImage(
                  AssetImage(dark ? texture.nightPath! : texture.path),
                  width: 300),
              alignment: Alignment.bottomCenter,
              fit: BoxFit.cover,
            ),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
                color: selected ? accent : ink.withAlpha(55),
                width: selected ? 2 : 1),
          ),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            SizedBox(
                height: 28,
                child:
                    Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Flexible(
                      child: FittedBox(
                          child: Text('Aa',
                              style: TextStyle(
                                  fontFamily: 'serif',
                                  fontSize: 22,
                                  color: ink)))),
                  if (selected) ...[
                    const SizedBox(width: 4),
                    Icon(Icons.check_circle, color: accent, size: 16),
                  ],
                ])),
            const SizedBox(height: 4),
            Text(label,
                textAlign: TextAlign.center,
                style: TextStyle(color: ink, fontSize: 13)),
          ]),
        ),
      ),
    );
  }
}
