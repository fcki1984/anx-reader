import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/writing_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:flutter/material.dart';
import 'package:iconsx_plus/iconsx_plus.dart';

enum StyleGroup { sizeSpacing, margins, text }

class _Control {
  final IconData icon;
  final String label;
  final double min;
  final double max;
  final int divisions;
  final double Function(BookStyle) read;
  final void Function(BookStyle, double) write;
  final String Function(double)? format;

  const _Control(this.icon, this.label, this.min, this.max, this.divisions,
      this.read, this.write,
      {this.format});

  String display(double value) =>
      format?.call(value) ??
      value.toStringAsFixed(value == value.roundToDouble() ? 0 : 1);
}

class BookStyleSliders extends StatefulWidget {
  const BookStyleSliders({
    super.key,
    required this.group,
    required this.onChanged,
  });

  final StyleGroup group;
  final ValueChanged<BookStyle> onChanged;

  @override
  State<BookStyleSliders> createState() => _BookStyleSlidersState();
}

class _BookStyleSlidersState extends State<BookStyleSliders> {
  final _defaults = BookStyle();
  // Keep the undo action inside the panel, including when it is in a dialog.
  final _undo = <_Control, double>{};
  bool _dragging = false;
  BookStyle? _draft;

  double _round(double v) => (v * 10).round() / 10;

  @override
  void dispose() {
    final pending = _draft;
    final onChanged = widget.onChanged;
    if (_dragging && pending != null) {
      _dragging = false;
      _draft = null;
      scheduleMicrotask(() {
        Prefs().saveBookStyleToPrefs(pending);
        onChanged(pending);
      });
    }
    super.dispose();
  }

  void _save(BookStyle style) {
    _dragging = false;
    _draft = null;
    Prefs().saveBookStyleToPrefs(style);
    widget.onChanged(style);
    setState(() {});
  }

  void _reset(Iterable<_Control> controls) {
    final style = _draft ?? Prefs().bookStyle;
    _undo.clear();
    for (final control in controls) {
      final original = control.read(style);
      final target = control.read(_defaults);
      if (original == target) continue;
      _undo[control] = original;
      control.write(style, target);
    }
    _save(style);
  }

  void _restore() {
    final style = _draft ?? Prefs().bookStyle;
    for (final entry in _undo.entries) {
      final control = entry.key;
      if (control.read(style) == control.read(_defaults)) {
        control.write(style, entry.value);
      }
    }
    _undo.clear();
    _save(style);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final vertical = Prefs().writingMode == WritingModeEnum.verticalRl;
    final enabled =
        widget.group == StyleGroup.margins || !Prefs().useBookStyles;
    if (!enabled && (_dragging || _draft != null)) {
      _dragging = false;
      _draft = null;
    }
    final style = _draft ?? Prefs().bookStyle;
    final (title, controls) = switch (widget.group) {
      StyleGroup.sizeSpacing => (
          l10n.readingSharedSizeSpacing,
          [
            _Control(Icons.format_size, l10n.readingPageFontSize, 0.5, 3, 25,
                (s) => s.fontSize, (s, v) => s.fontSize = v),
            _Control(Icons.line_weight, l10n.readingPageLineSpacing, 0, 3, 10,
                (s) => s.lineHeight, (s, v) => s.lineHeight = v),
            _Control(Icons.height, l10n.readingPageParagraphSpacing, 0, 5, 10,
                (s) => s.paragraphSpacing, (s, v) => s.paragraphSpacing = v),
          ]
        ),
      StyleGroup.margins => (
          l10n.readingSharedMargins,
          [
            _Control(
                vertical ? Bootstrap.arrows_vertical : Bootstrap.arrows,
                vertical
                    ? l10n.readingPageVerticleMargin
                    : l10n.readingPageSideMargin,
                0,
                20,
                20,
                (s) => s.sideMargin,
                (s, v) => s.sideMargin = v),
            _Control(
                vertical
                    ? Bootstrap.chevron_bar_right
                    : Bootstrap.chevron_bar_up,
                vertical
                    ? l10n.readingPageRightMargin
                    : l10n.readingPageTopMargin,
                0,
                200,
                20,
                (s) => s.topMargin,
                (s, v) => s.topMargin = v),
            _Control(
                vertical
                    ? Bootstrap.chevron_bar_left
                    : Bootstrap.chevron_bar_down,
                vertical
                    ? l10n.readingPageLeftMargin
                    : l10n.readingPageBottomMargin,
                0,
                200,
                20,
                (s) => s.bottomMargin,
                (s, v) => s.bottomMargin = v),
          ]
        ),
      StyleGroup.text => (
          l10n.readingSharedText,
          [
            _Control(Icons.format_indent_increase, l10n.readingPageIndent, -0.5,
                8, 17, (s) => s.indent, (s, v) => s.indent = v,
                format: (v) => v < 0
                    ? l10n.readingPageIndentNoChange
                    : v.toStringAsFixed(1)),
            _Control(Icons.compare_arrows, l10n.readingPageLetterSpacing, -3, 7,
                10, (s) => s.letterSpacing, (s, v) => s.letterSpacing = v),
            _Control(Icons.format_bold, l10n.readingPageFontWeight, 100, 900, 8,
                (s) => s.fontWeight, (s, v) => s.fontWeight = v),
            _Control(Icons.title, l10n.headingFontSize, 0.5, 2, 15,
                (s) => s.headingFontSize, (s, v) => s.headingFontSize = v),
          ]
        ),
    };

    bool canReset(_Control control) =>
        enabled && control.read(style) != control.read(_defaults);

    Widget slider(_Control control) {
      final value = control.read(style);
      return Row(
        children: [
          if (Prefs().showActionLabels)
            SizedBox(
              width: 64,
              child: Text(control.label,
                  style: Theme.of(context).textTheme.labelMedium),
            )
          else
            Tooltip(message: control.label, child: Icon(control.icon)),
          Expanded(
            child: Semantics(
              label: control.label,
              child: Slider(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                min: control.min,
                max: control.max,
                divisions: control.divisions,
                label: control.display(value),
                semanticFormatterCallback: control.display,
                value: value,
                onChangeStart: enabled
                    ? (_) {
                        _dragging = true;
                        _draft = Prefs().bookStyle.copyWith();
                      }
                    : null,
                onChanged: enabled
                    ? (v) {
                        final current = (_draft ?? Prefs().bookStyle).copyWith();
                        // The slider computes 1.8 as 1.799999... on some steps.
                        control.write(current, _round(v));
                        _undo.removeWhere((entry, _) =>
                            entry.read(current) != entry.read(_defaults));
                        if (_dragging) {
                          setState(() => _draft = current);
                          widget.onChanged(current);
                        } else {
                          _save(current);
                        }
                      }
                    : null,
                onChangeEnd: enabled
                    ? (v) {
                        final current = (_draft ?? Prefs().bookStyle).copyWith();
                        control.write(current, _round(v));
                        _undo.removeWhere((entry, _) =>
                            entry.read(current) != entry.read(_defaults));
                        _save(current);
                      }
                    : null,
              ),
            ),
          ),
          SizedBox(
            width: 36,
            child: FittedBox(
                fit: BoxFit.scaleDown, child: Text(control.display(value))),
          ),
          IconButton(
            tooltip: l10n.readingResetSetting(
                control.label, control.display(control.read(_defaults))),
            onPressed: canReset(control) ? () => _reset([control]) : null,
            icon: const Icon(Icons.restore, size: 20),
          ),
        ],
      );
    }

    return Column(
      children: [
        SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(title, style: Theme.of(context).textTheme.labelMedium),
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (_undo.isNotEmpty && enabled)
                    IconButton(
                      tooltip: l10n.commonUndo,
                      icon: const Icon(Icons.undo),
                      onPressed: _restore,
                    ),
                  TextButton(
                    onPressed:
                        controls.any(canReset) ? () => _reset(controls) : null,
                    child: Text(l10n.readingResetGroup),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (!enabled)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                l10n.useBookStylesControlledHint,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ),
        for (final control in controls) slider(control),
        if (widget.group == StyleGroup.text)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                l10n.readingPageFontSupportTip,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ),
      ],
    );
  }
}
