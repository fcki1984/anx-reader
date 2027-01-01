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

  // The text between the outer quotation marks. Traverse the trusted
  // boundaries in order instead of guessing where a quoted sentence ends.
  static String joined(List sources) =>
      sources.map((s) => s['text'] as String).join('」\n「');

  static String? quotedText(Map question) {
    final sources = question['selections'];
    if (sources is List && sources.isNotEmpty) return joined(sources);
    return question['selection']?['text'] as String?;
  }

  static const _location = ['bookKey', 'fileSha256', 'locator', 'chapter'];
  static const _search = [
    'bookTitle',
    'entityKey',
    'anchor',
    'format',
    'pdfRevision',
    'match',
    'matchOffset',
    'sectionIndex',
    'sectionTotal',
  ];

  /// Reader quotes share the attached edition. Search quotes in a free
  /// conversation carry independent, server-resolved positions and editions.
  /// Only the request's own text can be attached. Restoring one occurrence
  /// from an identical sentence elsewhere would lose its reading position.
  static List<_Selection>? verifyMany(
      Object? raw, Object? question, String book, String file,
      {Map? edited}) {
    final search = book.isEmpty;
    if (raw is! List ||
        raw.isEmpty ||
        question is! String ||
        (!search && file.isEmpty)) return null;
    final previous = edited?['selections'];
    if (edited != null &&
        (previous is! List || previous.length != raw.length)) {
      return null;
    }
    final result = <_Selection>[];
    for (final (i, entry) in raw.indexed) {
      if (entry is! Map ||
          (!search &&
              (entry['bookKey'] != book || entry['fileSha256'] != file)) ||
          entry['text'] is! String ||
          (entry['text'] as String).trim().isEmpty ||
          entry['chapter'] is! String ||
          entry['locator'] is! String) return null;
      if (search) {
        for (final key in ['bookKey', 'fileSha256', 'entityKey', 'anchor']) {
          if (entry[key] is! String || entry[key].isEmpty) return null;
        }
        if (entry['bookTitle'] is! String ||
            entry['format'] is! String ||
            entry['sectionIndex'] is! int ||
            entry['sectionTotal'] is! int ||
            entry['pdfRevision'] != null && entry['pdfRevision'] is! String ||
            entry['match'] != null && entry['match'] is! String ||
            entry['matchOffset'] != null && entry['matchOffset'] is! int) {
          return null;
        }
      }
      final item = {
        for (final key in _location) key: entry[key],
        'text': entry['text'],
        if (search)
          for (final key in _search)
            if (entry[key] != null) key: entry[key],
      };
      if (previous is List &&
          ((search && item.length != previous[i].length) ||
              item.keys.any((key) => previous[i][key] != item[key]))) {
        return null;
      }
      result.add(item);
    }
    String lines(String text) =>
        text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    return containsPassage(lines(question), lines(joined(result)))
        ? result
        : null;
  }

  static List<_Selection> storeMany(List sources, String question) {
    // When an edit normalizes CRLF, preserve the original bytes separately.
    if (!containsPassage(question, joined(sources))) {
      return sources.cast<_Selection>();
    }
    return [
      for (final source in sources)
        _pack(source as _Selection, source['text'] as String)
    ];
  }

  static _Selection _pack(_Selection source, String text) => {
        for (final key in _location) key: source[key],
        for (final key in _search)
          if (source[key] != null) key: source[key],
        'length': text.length,
        'digest': _digest(text),
      };

  static List<_Selection>? readMany(
      Object? saved, String? question, Object? book) {
    if (saved is! List ||
        saved.isEmpty ||
        question == null ||
        book != null && book is! String) {
      return null;
    }
    final instruction = chatInstruction(question);
    final items = <_Selection>[];
    var start = 1;
    for (final row in saved) {
      if (row is! Map) return null;
      final text = row['text'];
      if (text == null) {
        final n = row['length'];
        if (n is! int || n < 1 || n > instruction.length - start - 1)
          return null;
        final excerpt = instruction.substring(start, start + n);
        if (_digest(excerpt) != row['digest']) return null;
        items.add({..._Selection.from(row), 'text': excerpt});
        start += n + 3; // closing mark, newline, next opening mark
      } else {
        items.add(_Selection.from(row));
      }
    }
    final file = items.first['fileSha256'];
    return file is String
        ? verifyMany(items, question, book as String? ?? '', file)
        : null;
  }

  /// The Web composer already saves the complete passage inside the question.
  /// Record its extent and digest instead of a second copy, including when
  /// there are pinned references or the passage itself contains line breaks.
  /// API clients that send a separate passage need a snapshot of the text.
  static _Selection store(_Selection source, String question) {
    final text = source['text'] as String;
    if (!containsPassage(question, text)) return source;
    return _pack(source, text);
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
