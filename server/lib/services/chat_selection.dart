import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'chat_references.dart';

typedef _Selection = Map<String, dynamic>;

/// Citations are short public previews. A selected passage belongs to the
/// original question, so every answer version can recover the same source.
abstract final class ChatSelection {
  static const _previewLength = 260;

  static String preview(String text) {
    if (text.length <= _previewLength) return text;
    final last = text.codeUnitAt(_previewLength - 1);
    final end =
        last >= 0xd800 && last <= 0xdbff ? _previewLength - 1 : _previewLength;
    return '${text.substring(0, end)}…';
  }

  static bool containsPassage(String question, String text) {
    final content = chatInstruction(question);
    final quote = '「$text」';
    return content == quote ||
        content.startsWith('$quote\n') ||
        content.startsWith('$quote\r\n');
  }

  static bool matchesEdit(
      Object? previous, _Selection? proposed, Object? question) {
    if (previous is! Map ||
        proposed == null ||
        question is! String ||
        proposed.keys.any((key) => proposed[key] != previous[key]))
      return false;
    String lines(String text) =>
        text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    return containsPassage(lines(question), lines(proposed['text']));
  }

  static String _digest(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  /// The Web composer already saves the complete passage inside the question.
  /// Record its extent and digest instead of a second copy, including when
  /// there are pinned references or the passage itself contains line breaks.
  /// API clients that send a separate passage need a snapshot of the text.
  static _Selection store(_Selection source, String question) {
    final text = source['text'] as String;
    if (!containsPassage(question, text)) return source;
    return {
      for (final key in ['bookKey', 'fileSha256', 'locator', 'chapter'])
        key: source[key],
      'length': text.length,
      'digest': _digest(text),
    };
  }

  static _Selection? read(Object? saved, String? question, Object? book) {
    if (saved is! Map ||
        question == null ||
        book is! String ||
        book.isEmpty ||
        saved['bookKey'] != book ||
        saved['fileSha256'] is! String ||
        saved['fileSha256'].isEmpty ||
        saved['locator'] is! String ||
        saved['chapter'] is! String) return null;
    var text = saved['text'];
    if (text == null) {
      final length = saved['length'];
      final instruction = chatInstruction(question);
      if (length is! int || length <= 0 || length > instruction.length - 2) {
        return null;
      }
      text = instruction.substring(1, length + 1);
      if (!containsPassage(question, text) ||
          saved['digest'] != _digest(text)) {
        return null;
      }
    }
    if (text is! String || text.trim().isEmpty) return null;
    return {
      'bookKey': book,
      'fileSha256': saved['fileSha256'],
      'locator': saved['locator'],
      'chapter': saved['chapter'],
      'text': text,
    };
  }

  /// Use only the answer the reader actually chose for a retry. Already
  /// displayed legacy text has been checked against the parent question.
  static _Selection? legacyRetry(
      List messages, String retry, int parent, String bookKey) {
    final answer = messages
        .whereType<Map>()
        .where((m) => m['id'] == retry && m['role'] == 'assistant')
        .firstOrNull;
    final refs = answer?['citations'];
    if (answer == null || refs is! List || refs.isEmpty || refs.first is! Map) {
      return null;
    }
    final first = refs.first as Map;
    final text = answer['legacySelectionText'] ??
        (answer['quotedSelection'] == true ? first['excerpt'] : null);
    if (first['index'] != 1 ||
        first['bookKey'] != bookKey ||
        first['locator'] is! String ||
        first['locator'].isEmpty ||
        first['nativeRef'] != null ||
        text is! String ||
        text.isEmpty ||
        !containsPassage(messages[parent]['content'], text)) return null;
    return {
      'text': text,
      'chapter': first['chapter'] is String ? first['chapter'] : '',
      'locator': first['locator'],
      'excerpt': first['excerpt'],
      'marked': answer['quotedSelection'] == true,
    };
  }

  /// Older long selections lost their marker. Recover only a unique quoted
  /// prefix matching the stored Web preview on this answer. Nothing in that
  /// old record proves a file version, so never synthesize one.
  static String? legacyText(Object? question, Object? citations, Object? book) {
    if (question is! String ||
        citations is! List ||
        citations.isEmpty ||
        citations.first is! Map ||
        book is! String ||
        book.isEmpty) return null;
    final first = citations.first as Map;
    final excerpt = first['excerpt'];
    if (first['index'] != 1 ||
        first['bookKey'] != book ||
        first['locator'] is! String ||
        first['locator'].isEmpty ||
        first['nativeRef'] != null ||
        excerpt is! String ||
        excerpt.length != _previewLength + 1 ||
        !excerpt.endsWith('…')) return null;
    final content = chatInstruction(question);
    if (!content.startsWith('「') ||
        !content.startsWith(excerpt.substring(0, _previewLength), 1))
      return null;
    final end = content.indexOf('」\n', _previewLength + 2);
    if (end < 0 || end != content.lastIndexOf('」\n')) return null;
    return content.substring(1, end);
  }
}
