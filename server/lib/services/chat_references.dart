import 'dart:convert';
import 'package:crypto/crypto.dart';

/// Native ChatCitation blocks are part of the reader's original message.
/// Numbered evidence in assistant replies is independent of these quotes.
Iterable<String> chatReferenceBlocks(String content) sync* {
  if (!content.startsWith('> 【')) return;
  for (final section in content.split('\n\n')) {
    final lines = section.split('\n');
    if (!lines.first.startsWith('> 【') ||
        !lines.first.endsWith('】') ||
        lines.length < 2 ||
        !lines.skip(1).every((line) => line.startsWith('> '))) break;
    yield section;
  }
}

String chatInstruction(String content) {
  var offset = 0;
  for (final block in chatReferenceBlocks(content)) {
    if (!content.startsWith('\n\n', offset + block.length)) break;
    offset += block.length + 2;
  }
  return content.substring(offset);
}

/// Only the committed branch can supply text. Store the last prompt index
/// containing each quote (-1 for turns already covered by a summary).
class ChatPins {
  ChatPins(Object? raw)
      : _ids = raw is List ? raw.whereType<String>().toSet() : const {};

  final Set<String> _ids;
  final positions = <String, int>{};

  void observe(String content, int index) {
    if (_ids.isEmpty) return;
    for (final block in chatReferenceBlocks(content)) {
      if (_ids.contains(sha256.convert(utf8.encode(block)).toString())) {
        positions[block] = index;
      }
    }
  }
}
