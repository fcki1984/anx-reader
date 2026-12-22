import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/theme.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart';

/// The quick row in Style and the full background manager edit the same pairs.
class ColorPairs extends StatefulWidget {
  const ColorPairs({super.key, required this.themes, required this.onChanged});
  final List<ReadTheme> themes;
  final VoidCallback onChanged;

  @override
  State<ColorPairs> createState() => _ColorPairsState();
}

class _ColorPairsState extends State<ColorPairs> {
  late List<ReadTheme> _pairs = widget.themes;

  void _apply(ReadTheme theme) {
    Prefs().selectCustomColors(theme);
    widget.onChanged();
    setState(() {});
  }

  Future<void> _edit([ReadTheme? original]) async {
    final current = original ??
        Prefs().effectiveReadTheme(
            Theme.of(context).brightness == Brightness.dark, _pairs);
    final pair = ReadTheme(
        id: original?.id,
        textColor: current.textColor,
        backgroundColor: current.backgroundColor,
        backgroundImagePath: original?.backgroundImagePath ?? '');
    final action = await showDialog<bool>(
      context: context,
      builder: (context) =>
          _ColorEditor(pair: pair, canDelete: _pairs.length > 2),
    );
    if (!mounted || action == null) return;
    if (!action) {
      final l = L10n.of(context);
      final delete = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(l.paperDelete),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(l.commonCancel)),
            TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(l.commonDelete)),
          ],
        ),
      );
      if (delete != true) return;
      await themeDao.deleteTheme(pair.id!);
    } else if (original == null) {
      pair.id = await themeDao.insertTheme(pair);
    } else {
      await themeDao.updateTheme(pair);
    }
    final pairs = await themeDao.selectThemes();
    if (!mounted) return;
    setState(() => _pairs = pairs);
    if (action) {
      _apply(pair);
    } else if (Prefs().readTheme.id == pair.id && pairs.isNotEmpty) {
      _apply(pairs.first);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final saved = Prefs().readTheme;
    return SizedBox(
      height: 52,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        itemCount: _pairs.length + 1,
        itemBuilder: (context, index) {
          if (index == _pairs.length) {
            return IconButton(
                tooltip: l.paperNew,
                onPressed: _edit,
                icon: const Icon(Icons.add));
          }
          final pair = _pairs[index];
          final current = saved.paper == null &&
              (saved.id != null
                  ? saved.id == pair.id
                  : saved.textColor.toLowerCase() ==
                          pair.textColor.toLowerCase() &&
                      saved.backgroundColor.toLowerCase() ==
                          pair.backgroundColor.toLowerCase());
          return Semantics(
            button: true,
            selected: current,
            label: '${l.paperManual} ${index + 1}',
            child: InkWell(
              onTap: () => _apply(pair),
              onLongPress: () => _edit(pair),
              onSecondaryTap: () => _edit(pair),
              customBorder: const CircleBorder(),
              child: Container(
                margin: const EdgeInsets.all(5),
                width: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: Color(int.parse(pair.backgroundColor, radix: 16)),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: current
                        ? Theme.of(context).colorScheme.primary
                        : Theme.of(context).colorScheme.outlineVariant,
                    width: current ? 2.5 : 1,
                  ),
                ),
                child: Text('Aa',
                    style: TextStyle(
                        color: Color(int.parse(pair.textColor, radix: 16)),
                        fontSize: 14)),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _ColorEditor extends StatefulWidget {
  const _ColorEditor({required this.pair, required this.canDelete});
  final ReadTheme pair;
  final bool canDelete;
  @override
  State<_ColorEditor> createState() => _ColorEditorState();
}

class _ColorEditorState extends State<_ColorEditor> {
  Future<void> _pick(bool ink) async {
    final pair = widget.pair;
    final l = L10n.of(context);
    var selected = Color(
        int.parse(ink ? pair.textColor : pair.backgroundColor, radix: 16));
    final result = await showDialog<Color>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ink ? l.paperInk : l.paperColor),
        content: SingleChildScrollView(
            child: ColorPicker(
          hexInputBar: true,
          pickerColor: selected,
          onColorChanged: (color) => selected = color,
          pickerAreaHeightPercent: .8,
        )),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: Text(l.commonCancel)),
          TextButton(
              onPressed: () => Navigator.pop(ctx, selected),
              child: Text(l.commonOk)),
        ],
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      final color = result.toARGB32().toRadixString(16).padLeft(8, '0');
      if (ink) {
        pair.textColor = color;
      } else {
        pair.backgroundColor = color;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final pair = widget.pair;
    final l = L10n.of(context);
    return AlertDialog(
      title: Text(pair.id == null ? l.paperNew : l.paperManual),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(20),
            alignment: Alignment.center,
            decoration: BoxDecoration(
                color: Color(int.parse(pair.backgroundColor, radix: 16)),
                borderRadius: BorderRadius.circular(14)),
            child: Text('Aa  123',
                style: TextStyle(
                    color: Color(int.parse(pair.textColor, radix: 16)),
                    fontSize: 24)),
          ),
          if (_contrastRatio(
                Color(int.parse(pair.textColor, radix: 16)),
                Color(int.parse(pair.backgroundColor, radix: 16)),
              ) <
              4.5)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                l.readingPageLowContrastTip,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.error,
                  fontSize: 12,
                ),
              ),
            ),
          TextButton.icon(
              icon: const Icon(Icons.format_color_fill),
              label: Text(l.paperColor),
              onPressed: () => _pick(false)),
          TextButton.icon(
              icon: const Icon(Icons.format_color_text),
              label: Text(l.paperInk),
              onPressed: () => _pick(true)),
        ],
      ),
      actions: [
        if (pair.id != null && widget.canDelete)
          IconButton(
              onPressed: () => Navigator.pop(context, false),
              tooltip: l.commonDelete,
              icon: const Icon(Icons.delete_outline)),
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.commonCancel)),
        FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.commonSave)),
      ],
    );
  }

  double _contrastRatio(Color first, Color second) {
    final firstLuminance = first.computeLuminance();
    final secondLuminance = second.computeLuminance();
    final lighter =
        firstLuminance > secondLuminance ? firstLuminance : secondLuminance;
    final darker =
        firstLuminance > secondLuminance ? secondLuminance : firstLuminance;
    return (lighter + 0.05) / (darker + 0.05);
  }
}
