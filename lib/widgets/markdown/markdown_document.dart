part of 'markdown_input.dart';

/// Visible runs use UTF-16 offsets, like TextEditingValue. A run can substitute
/// a glyph (bullet, quote bar) but is always the length of its source slice.
/// Gaps between runs are Markdown delimiters.
class _Run {
  _Run(this.raw, this.offset, this.text, this.style);
  final int raw;
  final int offset;
  final String text;
  final _Style style;
}

enum _Inline { normal, marker, bold, italic, strike, code }

typedef _Style = ({int heading, bool quote, _Inline inline});

/// The source boundaries of a formatted span, including its delimiters.
class _Mark {
  _Mark(this.start, this.innerStart, this.innerEnd, this.end);
  final int start, innerStart, innerEnd, end;
}

class _Document {
  _Document(this.raw,
      {bool source = false, TextRange composing = TextRange.empty}) {
    if (source) {
      visible = raw;
    } else {
      _parse(composing);
      visible = runs.map((r) => r.text).join();
    }
  }

  final String raw;
  late final String visible;
  final runs = <_Run>[];
  final _marks = <_Mark>[];

  static final _prefix = RegExp(
      r'^ {0,3}(#{1,6}(?=[ \t]+\S)[ \t]+|>+|(?:[-+*]|\d{1,9}[.)])(?=[ \t]))');
  static final _inline = RegExp(
      r'\\[!-/:-@\[-`{-~]|(`+)(.+?)\1(?!`)|\*\*(?!\s)[^*]+?(?<!\s)\*\*|'
      r'__(?!\s)[^_]+?(?<!\s)__|~~(?!\s)[^~]+?(?<!\s)~~|'
      r'(?<!\*)\*(?![\s*])[^*]+?(?<!\s)\*(?!\*)|(?<!\w)_(?!\s)[^_]+?(?<!\s)_(?!\w)');
  static final _fence = RegExp(r'^ {0,3}(`{3,}|~{3,})');

  void _parse(TextRange composing) {
    var offset = 0;
    var heading = 0;
    var quote = false;
    void append(int start, int end,
        [_Inline type = _Inline.normal, String? replacement]) {
      if (start >= end) return;
      final text = replacement ?? raw.substring(start, end);
      runs.add(_Run(
          start, offset, text, (heading: heading, quote: quote, inline: type)));
      offset += text.length;
    }

    bool composingAt(int start, int end) =>
        !composing.isCollapsed &&
        composing.start < end &&
        composing.end > start;

    final lines = raw.split('\n');
    var start = 0;
    var inFence = false;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final end = start + line.length;
      final fence = _fence.firstMatch(line);
      if (fence != null && !inFence) {
        final marker = fence[1]!;
        var close = i + 1;
        var closeStart = end + 1;
        while (close < lines.length) {
          final candidate = lines[close].trim();
          if (candidate.startsWith(marker) &&
              candidate.replaceAll(marker[0], '').isEmpty) {
            break;
          }
          closeStart += lines[close++].length + 1;
        }
        // Keep unfinished delimiters editable until there is content to show.
        if (close < lines.length &&
            closeStart > end + 2 &&
            !composingAt(start, end + 1) &&
            !composingAt(closeStart - 1, closeStart + lines[close].length)) {
          final closeEnd = closeStart + lines[close].length;
          _marks.add(_Mark(start, end + 1, closeStart - 1, closeEnd));
          append(end + 1, closeStart - 1, _Inline.code);
          if (closeEnd < raw.length) append(closeEnd, closeEnd + 1);
          start = closeEnd + 1;
          i = close;
          continue;
        }
        inFence = true;
      }
      var cursor = start;
      if (inFence) {
        append(start, end, _Inline.code);
      } else {
        final prefix = _prefix.firstMatch(line);
        if (prefix != null && !composingAt(start, start + prefix.end)) {
          final token = prefix[1]!;
          cursor += prefix.end;
          if (token.startsWith('#')) {
            heading = token.trim().length;
            _marks.add(_Mark(start, cursor, end, end));
          } else {
            quote = token.startsWith('>');
            final marker = quote
                ? '│' * token.length
                : token.length == 1
                    ? '•'
                    : token;
            append(start, cursor, _Inline.marker,
                line.substring(0, prefix.end - token.length) + marker);
          }
        }
        for (final match in _inline.allMatches(line, cursor - start)) {
          final a = start + match.start;
          final b = start + match.end;
          final token = match[0]!;
          final (kind, width) = switch (token[0]) {
            '\\' => (_Inline.normal, 1),
            '`' => (_Inline.code, match[1]!.length),
            '~' => (_Inline.strike, 2),
            _ when token.startsWith('**') || token.startsWith('__') => (
                _Inline.bold,
                2
              ),
            _ => (_Inline.italic, 1),
          };
          final innerEnd = kind == _Inline.normal ? b : b - width;
          if (composingAt(a, a + width) || composingAt(innerEnd, b)) continue;
          append(cursor, a);
          _marks.add(_Mark(a, a + width, innerEnd, b));
          append(a + width, innerEnd, kind);
          cursor = b;
        }
        append(cursor, end);
      }
      heading = 0;
      quote = false;
      if (end < raw.length) append(end, end + 1);
      start = end + 1;
    }
  }

  int toVisible(int rawOffset) {
    if (rawOffset < 0 || runs.isEmpty) return rawOffset;
    for (final run in runs) {
      if (rawOffset <= run.raw + run.text.length) {
        return run.offset + (rawOffset - run.raw).clamp(0, run.text.length);
      }
    }
    return visible.length;
  }

  int toRaw(int offset, {bool left = false}) {
    if (offset < 0 || runs.isEmpty) return offset;
    for (final run in runs) {
      final end = run.offset + run.text.length;
      if (offset < end || (left && offset == end)) {
        return run.raw + offset - run.offset;
      }
    }
    return raw.length;
  }

  TextEditingValue fromView(TextEditingValue view) =>
      _mapValue(view, raw, (i, left) => toRaw(i, left: left));

  TextEditingValue toView(TextEditingValue source) =>
      _mapValue(source, visible, (i, _) => toVisible(i));

  /// Translate a single platform edit, anchoring ambiguous repeated text to
  /// the actual selection and caret. Keep paired delimiters balanced when the
  /// edit crosses the edge of a formatted span.
  TextEditingValue edit(TextEditingValue old, TextEditingValue next,
      TextSelection priorSelection) {
    final incoming = next.text;
    if (incoming.isEmpty) return next;
    var a = 0;
    var b = visible.length;
    var c = incoming.length;
    final caret = next.selection.isValid ? next.selection.end : c;
    final limit = old.selection.isValid ? old.selection.start : b;
    final selection = old.selection;
    if (selection.isValid &&
        !selection.isCollapsed &&
        incoming.length >= visible.length - selection.end + selection.start &&
        incoming.startsWith(visible.substring(0, selection.start)) &&
        incoming.endsWith(visible.substring(selection.end))) {
      // Replacing a selection with Markdown can leave a common suffix, e.g.
      // selecting the A in “## A” and pasting “# A”.
      a = selection.start;
      b = selection.end;
      c -= visible.length - b;
    } else {
      while (a < limit &&
          a < caret &&
          visible.codeUnitAt(a) == incoming.codeUnitAt(a)) {
        a++;
      }
      while (b > a &&
          c > a &&
          visible.codeUnitAt(b - 1) == incoming.codeUnitAt(c - 1)) {
        b--;
        c--;
      }
      // Some IMEs replace text away from the previous caret.
      while (
          a < b && a < c && visible.codeUnitAt(a) == incoming.codeUnitAt(a)) {
        a++;
      }
    }
    final added = incoming.substring(a, c);
    // A caret just inside a closing delimiter and one just outside it
    // have the same visible offset. Preserve the IME's original side.
    var start = toRaw(a);
    if (a == b &&
        old.selection.isCollapsed &&
        old.selection.start == a &&
        priorSelection.start == toRaw(a, left: true)) {
      start = priorSelection.start;
    }
    var end = a == b ? start : toRaw(b, left: true);
    var before = '';
    var after = '';
    if (a < b) {
      for (final mark in _marks) {
        // Joining lines removes the now-invalid heading on the second line.
        if (end == mark.start &&
            mark.end == mark.innerEnd &&
            raw[mark.start] != '\\' &&
            !added.endsWith('\n')) {
          end = mark.innerStart;
        }
        if (start >= mark.innerEnd || end <= mark.innerStart) continue;
        if (start <= mark.innerStart && end >= mark.innerEnd) {
          final replacing = start == mark.innerStart &&
              end == mark.innerEnd &&
              added.isNotEmpty &&
              !_prefix.hasMatch(added) &&
              !_inline.hasMatch(added) &&
              raw[mark.start] != '\\';
          if (!replacing) {
            if (start > mark.start) start = mark.start;
            if (end < mark.end) end = mark.end;
          }
        } else if (start < mark.innerStart && mark.end > mark.innerEnd) {
          after += raw.substring(mark.start, mark.innerStart);
        } else if (end > mark.innerEnd) {
          before = raw.substring(mark.innerEnd, mark.end) + before;
        }
      }
    }
    final updated = raw.replaceRange(start, end, '$before$added$after');
    return _mapValue(next, updated, (i, left) {
      if (i < a) return toRaw(i, left: left);
      if (i <= c) return start + before.length + i - a;
      return toRaw(i - c + b, left: left) + updated.length - raw.length;
    });
  }
}

TextEditingValue _mapValue(
    TextEditingValue input, String text, int Function(int, bool) map) {
  final s = input.selection;
  final r = input.composing;
  return TextEditingValue(
    text: text,
    selection: s.copyWith(
      baseOffset: map(s.baseOffset, s.baseOffset > s.extentOffset),
      extentOffset: map(s.extentOffset, s.extentOffset > s.baseOffset),
    ),
    composing: r.isValid
        ? TextRange(start: map(r.start, false), end: map(r.end, !r.isCollapsed))
        : TextRange.empty,
  );
}
