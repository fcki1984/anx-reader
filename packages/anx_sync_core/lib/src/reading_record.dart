import 'dart:convert';

/// Native and server share the exact representation of a version head.
/// Strict equality prevents accidentally accepting fields a peer will drop.
abstract final class ReadingRecord {
  static const kinds = {
    'roles',
    'skills',
    'chapters',
    'memories',
    'replacements',
    'glossaries',
    'corrections'
  };

  // The original web editor used the bare book key for its default language.
  static String glossaryId(String bookKey, String targetLang) =>
      switch (targetLang) {
        'zh-CN' => bookKey,
        'en-US' => '$bookKey.en',
        _ => '$bookKey.$targetLang',
      };

  static final _glossaryBook = RegExp(r'^md5:[a-f0-9]{32}$');
  static bool isGlossaryBook(String key) => _glossaryBook.hasMatch(key);
  static const glossaryLanguages = {
    'en',
    'zh-CN',
    'zh-TW',
    'ar',
    'bg',
    'ca',
    'crh-Latn',
    'crh',
    'hr',
    'cs',
    'da',
    'nl',
    'fi',
    'fr',
    'de',
    'el',
    'hi',
    'hu',
    'id',
    'it',
    'ja',
    'ko',
    'ms',
    'mt',
    'nb',
    'pl',
    'pt',
    'ro',
    'ru',
    'sk',
    'sl',
    'es',
    'sv',
    'ta',
    'te',
    'th',
    'tr',
    'uk',
    'vi'
  };

  static (String, String) glossaryTarget(String id) {
    final parts = id.split('.');
    final lang = parts.length == 1 ? 'zh-CN' : parts.last;
    if (!isGlossaryBook(parts.first) ||
        !glossaryLanguages.contains(lang) ||
        glossaryId(parts.first, lang) != id) {
      throw const FormatException('Invalid glossary identity');
    }
    return (parts.first, lang);
  }

  /// Native clients with the original catalog editor cannot apply longer
  /// records. Require an explicit opt-in before accepting them on that wire.
  static void validate(String kind, String id, String? raw,
      {bool longCatalog = false}) {
    final encoded = _encode(kind, id, raw, longCatalog: longCatalog);
    if (encoded != raw)
      throw const FormatException('Non-canonical reading record');
  }

  /// Browsers can send object keys in any order. Canonicalize only fresh
  /// records, never rewrite the bytes of an existing version head.
  static String fromWeb(String kind, String id, String raw) {
    final encoded = _encode(kind, id, raw)!;
    if (!_sameFields(jsonDecode(encoded), jsonDecode(raw))) {
      throw const FormatException('Invalid reading record fields');
    }
    return encoded;
  }

  static bool _sameFields(Object? a, Object? b) {
    if (a is List && b is List) {
      return a.length == b.length &&
          a.indexed.every((e) => _sameFields(e.$2, b[e.$1]));
    }
    if (a is Map && b is Map) {
      return a.length == b.length &&
          a.keys.every((k) => b.containsKey(k) && _sameFields(a[k], b[k]));
    }
    return a == b;
  }

  static String? _encode(String kind, String id, String? raw,
      {bool longCatalog = true}) {
    const invalid = FormatException('Invalid reading record');
    if (!kinds.contains(kind)) throw invalid;
    final page = kind == 'corrections';
    if (kind == 'glossaries') {
      glossaryTarget(id);
    } else if (!(page
            ? RegExp(r'^[a-f0-9]{64}/[1-9][0-9]{0,8}$')
            : RegExp(r'^[A-Za-z0-9_-]{1,128}$'))
        .hasMatch(id)) throw invalid;
    if (raw == null) return null;
    try {
      final m = jsonDecode(raw) as Map;
      final data = <String, dynamic>{};
      switch (kind) {
        case 'glossaries':
          final terms = Map<String, String>.from(m['terms'] as Map);
          if (terms.entries
              .any((e) => e.key.trim().isEmpty || e.value.trim().isEmpty)) {
            throw invalid;
          }
          data['terms'] = terms;
        case 'roles':
        case 'skills':
          final name = (m['name'] as String).trim(),
              body = (m['body'] as String).trim();
          if (name.isEmpty ||
              (!longCatalog && (name.length > 80 || body.length > 8000)) ||
              name.contains(RegExp(r'[\r\n]')) ||
              body.isEmpty) throw invalid;
          data.addAll({'name': name, 'body': body});
        case 'memories':
          final text = m['text'] as String;
          DateTime.fromMicrosecondsSinceEpoch(int.parse(id));
          if (text.trim().isEmpty) throw invalid;
          data.addAll({'text': text, 'tags': List<String>.from(m['tags'])});
          if (m.containsKey('sources')) {
            final sources = m['sources'] as List;
            data['sources'] = [
              for (final source in sources)
                if (source is Map &&
                    source.length == 2 &&
                    source.keys
                        .toSet()
                        .containsAll({'sessionId', 'messageId'}) &&
                    source['sessionId'] is String &&
                    (source['sessionId'] as String).trim().isNotEmpty &&
                    source['messageId'] is String &&
                    (source['messageId'] as String).trim().isNotEmpty)
                  {
                    'sessionId': source['sessionId'],
                    'messageId': source['messageId'],
                  }
                else
                  throw invalid,
            ];
          }
        case 'replacements':
          final find = m['find'] as String, book = m['book'] as String?;
          final regex = m['regex'] as bool;
          if (find.isEmpty ||
              book != null && !RegExp(r'^[a-f0-9]{64}$').hasMatch(book))
            throw invalid;
          if (regex) RegExp(find, unicode: true, multiLine: true);
          data.addAll({
            'find': find,
            'replacement': m['replacement'] as String,
            'book': book,
            'regex': regex,
            'translation': m['translation'] as bool
          });
        case 'chapters':
          final name = m['name'] as String, pattern = m['pattern'] as String;
          final sensitive = m['caseSensitive'] as bool,
              multi = m['multiLine'] as bool;
          if (name.trim().isEmpty ||
              pattern.isEmpty ||
              const {
                'default_chapter_rule',
                'cn_only_numeric',
                'cn_sections',
                'en_chapter_number',
                'en_volume_number'
              }.contains(id)) throw invalid;
          RegExp(pattern, caseSensitive: sensitive, multiLine: multi);
          data.addAll({
            'id': id,
            'name': name,
            'pattern': pattern,
            'samples': List<String>.from(m['samples']),
            'caseSensitive': sensitive,
            'multiLine': multi,
            'isBuiltin': false
          });
        case 'corrections':
          List<double> box(dynamic b) {
            if (b is! List || b.length != 4) throw invalid;
            return [for (final n in b) (n as num).toDouble()];
          }
          data.addAll({
            if (m['partial'] == true) 'partial': true,
            'lines': [
              for (final line in m['lines'] as List)
                {
                  'text': line['text'] as String,
                  'box': box(line['box']),
                  if (line['charBoxes'] is List && line['charBoxes'].isNotEmpty)
                    'charBoxes': [for (final b in line['charBoxes']) box(b)]
                }
            ]
          });
      }
      return jsonEncode(data);
    } on Object {
      throw invalid;
    }
  }
}
