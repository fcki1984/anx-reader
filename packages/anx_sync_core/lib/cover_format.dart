import 'dart:convert';

/// Covers from existing libraries may be extensionless, or named .png
/// regardless of the embedded file. Never parse markup as a web document.
bool hasSvgRoot(List<int> header) {
  final text = utf8.decode(header.take(8192).toList(), allowMalformed: true);
  var offset = 0;
  while (offset < text.length) {
    final tag = text.indexOf('<', offset);
    if (tag < 0 || text.substring(offset, tag).trim().isNotEmpty) return false;
    if (text.startsWith('<!--', tag) || text.startsWith('<?', tag)) {
      final close = text.startsWith('<!--', tag) ? '-->' : '?>';
      final end = text.indexOf(close, tag + 2);
      if (end < 0) return false;
      offset = end + close.length;
    } else if (text.startsWith('<!DOCTYPE svg', tag)) {
      final end = text.indexOf('>', tag + 2);
      if (end < 0) return false;
      offset = end + 1;
    } else {
      return RegExp(r'<svg(?:[\s/>])').matchAsPrefix(text, tag) != null;
    }
  }
  return false;
}
