import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/translate/ai.dart';
import 'package:anx_reader/service/translate/index.dart';

String glossaryBookKey(Book book) => book.md5?.trim().isNotEmpty == true
    ? 'md5:${book.md5!.trim().toLowerCase()}'
    : '${book.id}:${book.filePath}';

Map<String, String> decodeBookGlossary(String? raw) {
  if (raw == null) return {};
  try {
    final entries = jsonDecode(raw);
    if (entries is Map<String, dynamic>) {
      return {
        for (final MapEntry(:key, :value) in entries.entries)
          if (key.trim().isNotEmpty &&
              value is String &&
              value.trim().isNotEmpty)
            key: value,
      };
    }
  } on FormatException {
    // Invalid local preferences must not block reading.
  }
  return {};
}

/// AI translation requires a choice in the current reader. A saved book mode
/// or a service change must never give the WebView permission to start AI.
class EpubTranslationSession {
  EpubTranslationSession(this.bookId, {String? bookKey})
      : bookKey = bookKey ?? '$bookId:' {
    _settings = _currentSettings;
  }

  final int bookId;
  final String bookKey;
  TranslationModeEnum _aiMode = TranslationModeEnum.off;

  // Compare the stored JSON without sending the glossary into the WebView.
  late Record _settings;
  Record get _currentSettings {
    final prefs = Prefs();
    final service = prefs.fullTextTranslateService;
    final to = prefs.fullTextTranslateTo;
    return (
      service,
      prefs.fullTextTranslateFrom,
      to,
      glossary: service == TranslateService.ai
          ? prefs.bookGlossary(bookKey, to)
          : null,
    );
  }

  bool refreshSettings() {
    final current = _currentSettings;
    if (_settings == current) return false;
    _settings = current;
    _aiMode = TranslationModeEnum.off;
    return true;
  }

  TranslationModeEnum get mode =>
      Prefs().fullTextTranslateService == TranslateService.ai
          ? _aiMode
          : Prefs().getBookTranslationMode(bookId);

  set mode(TranslationModeEnum value) {
    if (Prefs().fullTextTranslateService == TranslateService.ai) {
      _aiMode = value;
    } else {
      _aiMode = TranslationModeEnum.off;
      Prefs().setBookTranslationMode(bookId, value);
    }
  }

  Future<Object?> translate(String text, {List<String>? sentences}) async {
    final current = mode;
    if (current == TranslationModeEnum.off ||
        current == TranslationModeEnum.originalOnly ||
        text.trim().isEmpty) {
      return null;
    }
    final prefs = Prefs();
    final to = prefs.fullTextTranslateTo;
    final service = prefs.fullTextTranslateService;
    final settings = _settings;
    final provider = service == TranslateService.ai
        ? AiTranslateProvider(
            isCurrent: () => mode == current && settings == _settings,
            glossary: decodeBookGlossary(prefs.bookGlossary(bookKey, to)))
        : service.provider;
    return provider.translateParagraph(
      text,
      prefs.fullTextTranslateFrom,
      to,
      sentences: current == TranslationModeEnum.sentence ? sentences : null,
    );
  }
}
