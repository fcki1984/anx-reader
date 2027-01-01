/// Strip private model envelopes while streaming. Keep only a potential tag
/// prefix across chunks, never the contents of an unfinished reasoning block.
class PublicChatDeltas {
  PublicChatDeltas({this.captureFollowUps = false});

  // Only an outer, completed suggestions block is public. Reuse the same
  // nesting and attribute parser as the visible answer, including resets
  // when a new tool call turns provisional answer text into public progress.
  final bool captureFollowUps;
  final _followUps = <String>[];
  Iterable<String> get followUps => _followUps;
  StringBuffer? _questions;

  static const _names = [
    'think',
    'think-block',
    'tool-step',
    'reply',
    'followup',
    'followups'
  ];
  static final _marker =
      RegExp('</?(${_names.join("|")})(?=[\\s/>])', caseSensitive: false);
  final _hidden = <String>[];
  String _pending = '';
  String? _tag;
  int? _quote;
  bool _slash = false;

  String add(String chunk) {
    final text = _pending + chunk;
    _pending = '';
    final out = StringBuffer();
    var i = 0;
    while (i < text.length) {
      // Attributes may contain >, or even an apparent closing tag. Skip
      // them through the matching quote, including across chunk boundaries.
      if (_tag != null) {
        final c = text.codeUnitAt(i++);
        if (_quote != null) {
          if (c == _quote) _quote = null;
        } else if (c == 34 || c == 39) {
          _quote = c;
        } else if (c == 62) {
          final tag = _tag!;
          if (tag.startsWith('/')) {
            if (_hidden.lastOrNull == tag.substring(1)) {
              _hidden.removeLast();
              if (_hidden.isEmpty && _questions != null) {
                _followUps.add(_questions.toString());
                _questions = null;
              }
            }
          } else if (!_slash) {
            if (captureFollowUps &&
                _hidden.isEmpty &&
                (tag == 'followup' || tag == 'followups')) {
              _questions = StringBuffer();
            }
            _hidden.add(tag);
          }
          _tag = null;
          _slash = false;
        } else {
          _slash = c == 47;
        }
        continue;
      }

      final start = text.indexOf('<', i);
      final destination = _hidden.isEmpty
          ? out
          : _hidden.length == 1
              ? _questions
              : null;
      destination?.write(text.substring(i, start < 0 ? text.length : start));
      if (start < 0) break;
      final match = _marker.matchAsPrefix(text, start);
      if (match != null) {
        _tag = match[0]!.substring(1).toLowerCase();
        i = match.end;
        continue;
      }
      if (text.length - start <= 13) {
        final tail = text.substring(start).toLowerCase();
        if (_names.any((name) =>
            '<$name'.startsWith(tail) || '</$name'.startsWith(tail))) {
          _pending = text.substring(start);
          break;
        }
      }
      destination?.write('<');
      i = start + 1;
    }
    return out.toString();
  }
}
