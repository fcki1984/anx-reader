import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/service/translate/index.dart';

/// AI translation requires a choice in the current reader. A saved book mode
/// or a service change must never give the WebView permission to start AI.
class EpubTranslationSession {
  EpubTranslationSession(this.bookId);

  final int bookId;
  TranslationModeEnum _aiMode = TranslationModeEnum.off;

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
    return Prefs().fullTextTranslateService.provider.translateParagraph(
          text,
          Prefs().fullTextTranslateFrom,
          Prefs().fullTextTranslateTo,
          sentences: current == TranslationModeEnum.sentence ? sentences : null,
        );
  }
}
