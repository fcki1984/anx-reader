import 'dart:async';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';

part 'markdown_document.dart';

/// [text] and [sourceValue] read and write the Markdown draft. The platform
/// edits [value] and [selection] in the coordinates of the current view.
class MarkdownInputController extends TextEditingController {
  bool _source = false;
  bool get source => _source;
  _Document _doc = _Document('');
  _Document? _viewBeforeToggle;

  @override
  String get text => _doc.raw;

  @override
  set text(String markdown) => sourceValue = TextEditingValue(text: markdown);

  TextEditingValue _draft = TextEditingValue.empty;
  TextEditingValue get sourceValue => _draft;

  set sourceValue(TextEditingValue draft) => _showDraft(draft);

  void _showDraft(TextEditingValue draft, {_Document? previousView}) {
    _draft = draft;
    _doc = _Document(draft.text, source: source, composing: draft.composing);
    _viewBeforeToggle =
        previousView?.visible == _doc.visible ? null : previousView;
    super.value = _Snapshot(_doc.toView(draft), text, source);
  }

  /// Like TextField.onChanged, but also fires for edits that change markup
  /// while leaving the visible text unchanged. Set [text] or [sourceValue]
  /// to load a draft without saving it as a new user edit.
  ValueChanged<String>? onMarkdownChanged;

  @override
  void clear() {
    sourceValue =
        const TextEditingValue(selection: TextSelection.collapsed(offset: 0));
  }

  @override
  set value(TextEditingValue edit) {
    if (edit == value) return;
    final oldView = _viewBeforeToggle;
    _viewBeforeToggle = null;
    // An IME may finish or mark the word it saw *before* a view switch.
    // Map only a composing update at that exact caret. A new selection,
    // draft or actual edit must let the reader remove Markdown normally.
    if (oldView != null &&
        edit is! _Snapshot &&
        edit.text == oldView.visible &&
        edit.selection.isCollapsed &&
        edit.selection.isValid &&
        edit.selection == oldView.toView(_draft).selection &&
        (!edit.composing.isCollapsed || !_draft.composing.isCollapsed)) {
      final composing = oldView.fromView(edit).composing;
      _showDraft(_draft.copyWith(composing: composing), previousView: oldView);
      return;
    }
    final previous = text;
    if (edit is _Snapshot && (edit.markdown != text || edit.source != source)) {
      // Flutter's UndoHistory restores an earlier view and its exact draft.
      _source = edit.source;
      _doc = _Document(edit.markdown, source: source);
      _draft = _doc.fromView(edit);
      super.value = edit;
    } else if (edit.text == value.text && edit.composing == value.composing) {
      _draft = _doc.fromView(edit);
      super.value = _Snapshot(edit, text, source);
    } else if (source) {
      sourceValue = edit;
    } else if (edit.text == value.text) {
      sourceValue = _doc.fromView(edit);
    } else {
      sourceValue = _doc.edit(value, edit, _draft.selection);
    }
    if (previous != text) onMarkdownChanged?.call(text);
  }

  void toggleSource() {
    _source = !_source;
    _showDraft(_draft, previousView: _doc);
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    if (source || text.isEmpty) {
      return super.buildTextSpan(
          context: context, style: style, withComposing: withComposing);
    }
    final colors = Theme.of(context).colorScheme;
    final code = TextStyle(
        fontFamily: 'monospace',
        backgroundColor: colors.surfaceContainerHighest);
    final composing = withComposing && value.isComposingRangeValid
        ? value.composing
        : TextRange.empty;
    final spans = <TextSpan>[];
    for (final run in _doc.runs) {
      final s = run.style;
      final block = s.heading > 0
          ? TextStyle(
              fontSize: (style?.fontSize ?? 16) *
                  const [1.0, 1.65, 1.4, 1.25, 1.15, 1.1, 1.05][s.heading],
              fontWeight: FontWeight.bold)
          : s.quote
              ? TextStyle(
                  color: colors.onSurfaceVariant, fontStyle: FontStyle.italic)
              : null;
      final inline = switch (s.inline) {
        _Inline.normal => null,
        _Inline.marker =>
          TextStyle(color: colors.primary, fontWeight: FontWeight.bold),
        _Inline.bold => const TextStyle(fontWeight: FontWeight.bold),
        _Inline.italic => const TextStyle(fontStyle: FontStyle.italic),
        _Inline.strike =>
          const TextStyle(decoration: TextDecoration.lineThrough),
        _Inline.code => code,
      };
      final format = block?.merge(inline) ?? inline;
      final part = run.text;
      final start = (composing.start - run.offset).clamp(0, part.length);
      final end = (composing.end - run.offset).clamp(0, part.length);
      if (start == end) {
        spans.add(TextSpan(text: part, style: format));
        continue;
      }
      spans.add(TextSpan(style: format, children: [
        if (start > 0) TextSpan(text: part.substring(0, start)),
        TextSpan(
            text: part.substring(start, end),
            style: const TextStyle(decoration: TextDecoration.underline)),
        if (end < part.length) TextSpan(text: part.substring(end)),
      ]));
    }
    return TextSpan(style: style, children: spans);
  }
}

/// Flutter's undo stack stores TextEditingValues and clears composing on
/// Android via copyWith. Keep the corresponding Markdown with each snapshot.
class _Snapshot extends TextEditingValue {
  _Snapshot(TextEditingValue view, this.markdown, this.source)
      : super(
            text: view.text,
            selection: view.selection,
            composing: view.composing);
  final String markdown;
  final bool source;

  @override
  bool operator ==(Object other) =>
      super == other &&
      (other is! _Snapshot ||
          other.markdown == markdown && other.source == source);

  // Platform TextEditingValues also compare equal to their visible snapshot.
  @override
  // ignore: unnecessary_overrides
  int get hashCode => super.hashCode;

  @override
  TextEditingValue copyWith(
      {String? text, TextSelection? selection, TextRange? composing}) {
    final next =
        super.copyWith(text: text, selection: selection, composing: composing);
    return next.text == this.text ? _Snapshot(next, markdown, source) : next;
  }
}

class MarkdownSourceButton extends StatefulWidget {
  const MarkdownSourceButton(this.controller, {super.key});
  final MarkdownInputController controller;

  @override
  State<MarkdownSourceButton> createState() => _MarkdownSourceButtonState();
}

class _MarkdownSourceButtonState extends State<MarkdownSourceButton> {
  final _hint = OverlayPortalController();
  Timer? _timer;

  void _toggle() {
    _timer?.cancel();
    widget.controller.toggleSource();
    if (widget.controller.source) {
      _hint.hide();
    } else {
      _hint.show();
      _timer = Timer(const Duration(seconds: 3), () {
        // Sending can remove the portal while the composer stays mounted.
        if (_hint.isShowing) _hint.hide();
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final controller = widget.controller;
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => controller.text.isEmpty
          ? const SizedBox.shrink()
          : OverlayPortal.overlayChildLayoutBuilder(
              controller: _hint,
              overlayChildBuilder: (context, info) {
                // Both composers sit at the bottom of the screen. A SnackBar
                // here covers Send just when the reader finishes editing.
                final anchor = MatrixUtils.transformRect(
                    info.childPaintTransform, Offset.zero & info.childSize);
                return Positioned(
                  left: 12,
                  right: 12,
                  bottom: info.overlaySize.height - anchor.top + 8,
                  child: IgnorePointer(
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 420),
                        child: Material(
                          borderRadius: BorderRadius.circular(12),
                          color: theme.colorScheme.inverseSurface,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 8),
                            child: Text(l.aiInputPreviewHint,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                    color: theme.colorScheme.onInverseSurface)),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
              child: IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: controller.source
                    ? l.markdownShowFormatting
                    : l.markdownShowSource,
                onPressed: _toggle,
                icon: Icon(controller.source ? Icons.text_format : Icons.code,
                    size: 20),
              ),
            ),
    );
  }
}
