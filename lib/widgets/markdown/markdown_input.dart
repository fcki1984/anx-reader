import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';

/// Style the original characters in place. Flutter keeps its normal UTF-16
/// offsets, editing history, selection handles and platform input connection.
class MarkdownInputController extends TextEditingController {
  bool _source = false;
  bool get source => _source;

  void toggleSource() {
    _source = !_source;
    notifyListeners();
  }

  static final _prefix =
      RegExp(r'^ {0,3}(#{1,6}(?=\s|$)|>+|(?:[-+*]|\d{1,9}[.)])(?=\s))');
  static final _inline =
      RegExp(r'\\[\\*_~`]|`[^`]+`|\*\*[^*]+\*\*|__[^_]+__|~~[^~]+~~|'
          r'\*(?!\s)[^*]+\*|(?<!\w)_(?!\s)[^_]+_(?!\w)');

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    if (_source || text.isEmpty) {
      return super.buildTextSpan(
          context: context, style: style, withComposing: withComposing);
    }
    final colors = Theme.of(context).colorScheme;
    final marker =
        TextStyle(color: colors.primary, fontWeight: FontWeight.bold);
    final code = TextStyle(
        fontFamily: 'monospace',
        backgroundColor: colors.surfaceContainerHighest);
    final composing = withComposing && value.isComposingRangeValid
        ? value.composing
        : TextRange.empty;
    final spans = <TextSpan>[];
    var offset = 0;
    void append(String part, [TextStyle? format]) {
      if (part.isEmpty) return;
      final start = (composing.start - offset).clamp(0, part.length);
      final end = (composing.end - offset).clamp(0, part.length);
      offset += part.length;
      if (start == end) {
        spans.add(TextSpan(text: part, style: format));
        return;
      }
      spans.add(TextSpan(style: format, children: [
        if (start > 0) TextSpan(text: part.substring(0, start)),
        TextSpan(
            text: part.substring(start, end),
            style: const TextStyle(decoration: TextDecoration.underline)),
        if (end < part.length) TextSpan(text: part.substring(end)),
      ]));
    }

    var fenced = false;
    final lines = text.split('\n');
    for (var i = 0; i < lines.length; i++) {
      if (i > 0) append('\n');
      final line = lines[i];
      final fence = line.trimLeft().startsWith('```');
      if (fence || fenced) {
        if (fence) fenced = !fenced;
        append(line, code);
        continue;
      }
      var cursor = 0;
      TextStyle? block;
      final prefix = _prefix.firstMatch(line);
      if (prefix != null) {
        final symbol = prefix[1]!;
        if (symbol.startsWith('#')) {
          block = TextStyle(
              fontSize:
                  (style?.fontSize ?? 16) * (symbol.length <= 2 ? 1.15 : 1.05),
              fontWeight: FontWeight.bold);
        } else if (symbol.startsWith('>')) {
          block = TextStyle(
              color: colors.onSurfaceVariant, fontStyle: FontStyle.italic);
        }
        cursor = prefix.end;
        append(line.substring(0, cursor), marker);
      }
      for (final match in _inline.allMatches(line, cursor)) {
        append(line.substring(cursor, match.start), block);
        final token = match[0]!;
        final format = switch (token[0]) {
          '\\' => null,
          '`' => code,
          '~' => const TextStyle(decoration: TextDecoration.lineThrough),
          _ when token.startsWith('**') || token.startsWith('__') =>
            const TextStyle(fontWeight: FontWeight.bold),
          _ => const TextStyle(fontStyle: FontStyle.italic),
        };
        append(token, block?.merge(format) ?? format);
        cursor = match.end;
      }
      append(line.substring(cursor), block);
    }
    return TextSpan(style: style, children: spans);
  }
}

class MarkdownSourceButton extends StatelessWidget {
  const MarkdownSourceButton(this.controller, {super.key});
  final MarkdownInputController controller;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => controller.text.isEmpty
          ? const SizedBox.shrink()
          : IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: controller.source
                  ? l.markdownShowFormatting
                  : l.markdownShowSource,
              onPressed: controller.toggleSource,
              icon: Icon(controller.source ? Icons.text_format : Icons.code,
                  size: 20),
            ),
    );
  }
}
