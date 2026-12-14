import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_prompts.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/translate/epub_translation_cache.dart';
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

enum TranslationResume { manual, cached, automatic }

extension on TranslationModeEnum {
  bool get showsTranslation =>
      this != TranslationModeEnum.off &&
      this != TranslationModeEnum.originalOnly;
}

/// Display preferences never authorize a model. Only an explicit, device-local
/// choice for this book and these exact translation settings may resume AI.
class EpubTranslationSession {
  EpubTranslationSession(this.bookId, {String? bookKey, this.cache})
      : bookKey = bookKey ?? '$bookId:' {
    _settings = _currentSettings;
    _restore();
  }

  final int bookId;
  final String bookKey;
  final EpubTranslationCache? cache;
  late final String _bookHash = translationDigest(bookKey);
  String get _key => 'localEpubTranslation.$_bookHash';
  late String _settings;
  int _revision = 0;
  bool _closed = false;
  TranslationModeEnum _aiMode = TranslationModeEnum.off;
  bool _cachedOnly = false;
  bool _stacked = false;
  bool get stacked => _stacked;

  void setStacked(bool enabled) {
    if (_closed || _stacked == enabled) return;
    _stacked = enabled;
    _save();
  }

  bool get cachedOnly => _cachedOnly && isAi;
  bool get isAi => Prefs().fullTextTranslateService == TranslateService.ai;
  bool get active => mode.showsTranslation;
  bool get canContinue => isAi && !running && _wasOn;
  bool get running => active && !cachedOnly;
  bool _wasOn = false;
  TranslationResume _resume = TranslationResume.manual;
  TranslationResume get resume => _resume;
  TranslationModeEnum _preferred = TranslationModeEnum.bilingual;
  TranslationModeEnum get preferred => active ? mode : _preferred;

  String get _currentSettings {
    final prefs = Prefs();
    final to = prefs.fullTextTranslateTo;
    final target = isAi
        ? resolveAiProvider(loadAiProviders(), AiScenario.translate)
        : null;
    return translationDigest([
      prefs.fullTextTranslateService.name,
      prefs.fullTextTranslateFrom.code,
      to.code,
      if (isAi) ...[
        target?.id,
        target?.url,
        target?.protocol.name,
        target?.model,
        target?.reasoningEffort.name,
        prefs.getAiPrompt(AiPrompts.fullTextTranslate),
        prefs.bookGlossary(bookKey, to),
      ]
    ]);
  }

  void _restore() {
    final prefs = Prefs();
    final legacy = prefs.getBookTranslationMode(bookId);
    final raw = prefs.prefs.get(_key);
    if (raw is String) {
      try {
        final saved = jsonDecode(raw);
        if (saved is Map && saved['mode'] is String) {
          final last = TranslationModeEnum.fromCode(saved['mode']);
          if (last.showsTranslation) _preferred = last;
          _wasOn = saved['aiOn'] == true;
          _stacked = saved['stacked'] == true;
          if (isAi && saved['scope'] == _settings) {
            _resume = TranslationResume.values
                    .where((e) => e.name == saved['resume'])
                    .firstOrNull ??
                TranslationResume.manual;
          }
        }
      } on FormatException {
        // Ignore invalid local state and fall back to manual activation.
      }
    }
    if (!isAi && legacy.showsTranslation) _preferred = legacy;
    if (isAi && _wasOn && _resume != TranslationResume.manual) {
      _aiMode = _preferred;
      _cachedOnly = _resume == TranslationResume.cached;
    }
  }

  void _save() {
    Prefs().prefs.setString(
        _key,
        jsonEncode({
          'mode': _preferred.code,
          'stacked': _stacked,
          'aiOn': _wasOn,
          'scope': _settings,
          'resume': _resume.name
        }));
  }

  bool refreshSettings() {
    final current = _currentSettings;
    if (_settings == current) return false;
    _revision++;
    _settings = current;
    _aiMode = TranslationModeEnum.off;
    _resume = TranslationResume.manual;
    _cachedOnly = false;
    _save();
    return true;
  }

  TranslationModeEnum get mode =>
      isAi ? _aiMode : Prefs().getBookTranslationMode(bookId);

  set mode(TranslationModeEnum value) {
    _revision++;
    if (value.showsTranslation) _preferred = value;
    if (isAi) {
      _aiMode = value;
      _wasOn = value.showsTranslation;
      _cachedOnly = false;
    } else {
      _aiMode = TranslationModeEnum.off;
      Prefs().setBookTranslationMode(bookId, value);
    }
    _save();
  }

  void choose(TranslationModeEnum value) {
    if (!value.showsTranslation) return;
    if (running) {
      mode = value;
      return;
    }
    _preferred = value;
    if (cachedOnly) {
      _revision++;
      _aiMode = value;
    }
    _save();
  }

  void toggle() => mode = running ? TranslationModeEnum.off : preferred;

  void setResume(TranslationResume value) {
    if (!isAi || refreshSettings()) return;
    _resume = value;
    if (cachedOnly && value != TranslationResume.cached) {
      _revision++;
      _aiMode = TranslationModeEnum.off;
      _cachedOnly = false;
    }
    _save();
  }

  Future<void> reset() async {
    mode = TranslationModeEnum.off;
    Prefs().setBookTranslationMode(bookId, TranslationModeEnum.off);
    _preferred = TranslationModeEnum.bilingual;
    _stacked = false;
    _wasOn = false;
    _resume = TranslationResume.manual;
    await Prefs().prefs.remove(_key);
  }

  Future<void> clearCache() async {
    mode = TranslationModeEnum.off;
    await cache?.clear(_bookHash);
  }

  void close() {
    _closed = true;
    _revision++;
  }

  /// Keep sentence keys independent of viewport width and page boundaries.
  /// A missing or misaligned line must never be shown against another sentence.
  Future<List<String?>?> translateParallel(List<String> sentences) async {
    if (sentences.isEmpty ||
        sentences.length > 8 ||
        sentences.any((s) => s.trim().isEmpty)) {
      return null;
    }
    final revision = _revision;
    bool valid() =>
        !_closed &&
        revision == _revision &&
        mode == TranslationModeEnum.parallel &&
        _settings == _currentSettings;
    if (!valid()) return null;

    final prefs = Prefs();
    final to = prefs.fullTextTranslateTo;
    final from = prefs.fullTextTranslateFrom;
    final service = prefs.fullTextTranslateService;
    final store = isAi ? cache : null;
    final values = <String, String>{};
    String key(String text) => translationDigest([_settings, text, null]);
    final missing = <String>[];
    for (final text in sentences.toSet()) {
      final hit = await store?.read(_bookHash, key(text), null);
      if (!valid()) return null;
      if (hit is String) {
        values[text] = hit;
      } else {
        missing.add(text);
      }
    }

    if (missing.isNotEmpty && !cachedOnly) {
      final provider = isAi
          ? AiTranslateProvider(
              isCurrent: valid,
              glossary: decodeBookGlossary(prefs.bookGlossary(bookKey, to)))
          : service.provider;
      final results = missing.length == 1
          ? [
              await provider.translateTextOnly(missing.single, from, to,
                  isFullText: true)
            ]
          : await provider.translateSentences(missing, from, to);
      if (!valid()) return null;
      if (results != null && results.length == missing.length) {
        for (final (i, text) in missing.indexed) {
          if (results[i].trim().isEmpty) continue;
          values[text] = results[i];
          await store?.write(_bookHash, key(text), results[i]);
          if (!valid()) return null;
        }
      }
    }
    return [for (final text in sentences) values[text]];
  }

  Future<Object?> translate(String text, {List<String>? sentences}) async {
    final current = mode;
    if (_closed ||
        current == TranslationModeEnum.parallel ||
        !current.showsTranslation ||
        text.trim().isEmpty) {
      return null;
    }
    final revision = _revision;
    bool valid() =>
        !_closed &&
        revision == _revision &&
        mode == current &&
        _settings == _currentSettings;
    if (!valid()) return null;
    final prefs = Prefs();
    final to = prefs.fullTextTranslateTo;
    final from = prefs.fullTextTranslateFrom;
    final service = prefs.fullTextTranslateService;
    final parts = current == TranslationModeEnum.sentence ? sentences : null;
    final store = isAi ? cache : null;
    final digest =
        store == null ? '' : translationDigest([_settings, text, parts]);
    if (store != null) {
      final hit = await store.read(_bookHash, digest, parts?.length);
      if (!valid()) return null;
      if (hit != null) return hit;
    }
    if (cachedOnly) return null;
    final provider = service == TranslateService.ai
        ? AiTranslateProvider(
            isCurrent: valid,
            glossary: decodeBookGlossary(prefs.bookGlossary(bookKey, to)))
        : service.provider;
    final result =
        await provider.translateParagraph(text, from, to, sentences: parts);
    if (!valid()) return null;
    if (store != null &&
        result != null &&
        (result is! String || result.trim().isNotEmpty)) {
      await store.write(_bookHash, digest, result);
    }
    return valid() ? result : null;
  }
}
