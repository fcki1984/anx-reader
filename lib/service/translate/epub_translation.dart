import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/service/translate/ai.dart';
import 'package:anx_reader/service/translate/cloud_translate.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/translate/index.dart';

export 'package:anx_reader/service/reading_cache.dart' show glossaryBookKey;

String translationProfile(
    TranslateService service, LangListEnum from, LangListEnum to,
    {String? bookKey, bool fullText = true}) {
  final prefs = Prefs();
  final scope = CloudTranslateProvider.scope;
  if (scope != null) {
    // Preferences and glossaries sync independently of destination consent.
    // Resolve them locally so a valid cached translation also works offline.
    final ai = CloudTranslateProvider.config(fullText: fullText)?['provider'] == 'ai';
    return readingDigest([
      'cloud',
      scope,
      if (!fullText) 'selection',
      CloudTranslateProvider.languageCode(from, source: true, fullText: fullText),
      CloudTranslateProvider.languageCode(to, source: false, fullText: fullText),
      if (ai) prefs.translationRequirements,
      bookKey,
      if (bookKey != null) prefs.bookGlossary(bookKey, to)
    ]);
  }
  final ai = service == TranslateService.ai;
  final target =
      ai ? resolveAiProvider(loadAiProviders(), AiScenario.translate) : null;
  final config = ai ? null : prefs.getTranslateServiceConfig(service);
  return readingDigest([
    service.name,
    if (service.isRemoved) 'removed',
    from.code,
    to.code,
    if (ai) ...[
      if (CloudServiceProfile.scope('ai') case final scope?) scope,
      target?.id,
      target?.url,
      target?.protocol.name,
      target?.model,
      target?.reasoningEffort.name,
      'translation-template-v1',
      prefs.translationRequirements,
      if (bookKey != null) prefs.bookGlossary(bookKey, to),
    ] else ...[
      config?['api_url'],
      config?['region'],
    ],
  ]);
}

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
  final ReadingCache? cache;
  late final String _bookHash = readingDigest(bookKey);
  String get _key => 'localEpubTranslation.$_bookHash';
  String? _cloudScope = CloudTranslateProvider.scope;
  bool _holdLegacy = false;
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
  bool get isCloud => CloudTranslateProvider.scope != null;
  bool get isAi =>
      !isCloud && Prefs().fullTextTranslateService == TranslateService.ai;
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
    return translationProfile(prefs.fullTextTranslateService,
        prefs.fullTextTranslateFrom, prefs.fullTextTranslateTo,
        bookKey: bookKey);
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
          _wasOn = !isCloud && saved['aiOn'] == true;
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
    if (!isCloud && !isAi && legacy.showsTranslation) _preferred = legacy;
    if (isAi && _wasOn && _resume != TranslationResume.manual) {
      _aiMode = _preferred;
      _cachedOnly = _resume == TranslationResume.cached;
    }
  }

  void _save() {
    final prefs = Prefs().prefs;
    // The display belongs to the original. A separate destination must never
    // read or replace the local provider's consent to automatically send text.
    final display = <String, dynamic>{
      'mode': _preferred.code,
      'stacked': _stacked,
    };
    if (isCloud) {
      final raw = prefs.get(_key);
      if (raw is String) {
        try {
          final saved = jsonDecode(raw);
          if (saved is Map) {
            for (final name in ['aiOn', 'scope', 'resume']) {
              if (saved.containsKey(name)) display[name] = saved[name];
            }
          }
        } on FormatException {
          // A malformed local entry grants no permission.
        }
      }
    } else {
      display
          .addAll({'aiOn': _wasOn, 'scope': _settings, 'resume': _resume.name});
    }
    prefs.setString(_key, jsonEncode(display));
  }

  bool refreshSettings() {
    final current = _currentSettings;
    if (_settings == current) return false;
    _revision++;
    _settings = current;
    _aiMode = TranslationModeEnum.off;
    _resume = TranslationResume.manual;
    _cachedOnly = false;
    final scope = CloudTranslateProvider.scope;
    if (_cloudScope != scope) {
      // Switching services while a book is open must not resume a saved
      // local mode and send the visible page to the previous destination.
      _holdLegacy = scope == null;
      _cloudScope = scope;
      _wasOn = false;
    } else {
      _save();
    }
    return true;
  }

  TranslationModeEnum get mode => isCloud || isAi || _holdLegacy
      ? _aiMode
      : Prefs().getBookTranslationMode(bookId);

  set mode(TranslationModeEnum value) {
    _holdLegacy = false;
    _revision++;
    if (value.showsTranslation) _preferred = value;
    if (isCloud || isAi) {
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
    await cache?.clear(book: _bookHash, kind: ReadingCacheKind.translations);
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
    if (mode != TranslationModeEnum.parallel) return null;
    final result = await _translate('', sentences);
    return result is List<String?> ? result : null;
  }

  Future<Object?> translate(String text, {List<String>? sentences}) async {
    if (mode == TranslationModeEnum.parallel || text.trim().isEmpty) {
      return null;
    }
    return _translate(
        text, mode == TranslationModeEnum.sentence ? sentences : null);
  }

  Future<Object?> _translate(String text, List<String>? parts) async {
    final current = mode;
    final parallel = current == TranslationModeEnum.parallel;
    final revision = _revision;
    final cacheRevision = cache?.revision;
    bool valid() =>
        !_closed &&
        current.showsTranslation &&
        revision == _revision &&
        mode == current &&
        _settings == _currentSettings;
    if (!valid()) return null;

    final prefs = Prefs();
    if (!isCloud && prefs.fullTextTranslateService.isRemoved) {
      throw StateError('Translation service removed');
    }
    final to = prefs.fullTextTranslateTo;
    final from = prefs.fullTextTranslateFrom;
    final provider = isCloud
        ? CloudTranslateProvider(prefs.fullTextTranslateService,
            bookKey: bookKey, current: valid, fullText: true)
        : isAi
            ? AiTranslateProvider(
                isCurrent: valid,
                glossary: decodeBookGlossary(prefs.bookGlossary(bookKey, to)))
            : prefs.fullTextTranslateService.provider;
    String key(String source, [List<String>? lines]) =>
        readingDigest([_settings, source, lines]);
    final digest = key(text, parts);
    if (!parallel && cache != null) {
      // Preserve whole-paragraph entries and v1 aligned batches.
      final hit = await cache!.read(_bookHash, digest, parts?.length);
      if (!valid()) return null;
      if (hit != null) return hit;
    }

    // Aligned sentence translations are reusable in both layouts. Do not
    // assemble a paragraph from unrelated parts on a stale reader callback.
    String compact(String s) => s.replaceAll(RegExp(r'\s+'), '');
    final aligned = parts != null &&
        parts.length > 1 &&
        compact(parts.join()) == compact(text);
    if (parts != null && (parallel || aligned)) {
      final values = <String, String>{};
      final missing = <String>[];
      for (final line in parts.toSet()) {
        final hit = await cache?.read(_bookHash, key(line), null);
        if (!valid()) return null;
        if (hit is String) {
          values[line] = hit;
        } else {
          missing.add(line);
        }
      }
      if (missing.isNotEmpty && !cachedOnly) {
        final results = missing.length == 1
            ? [
                await provider.translateTextOnly(missing.single, from, to,
                    isFullText: true)
              ]
            : await provider.translateSentences(missing, from, to,
                contextText: parallel ? null : text);
        if (!valid()) return null;
        if (results != null && results.length == missing.length) {
          for (final (i, line) in missing.indexed) {
            if (results[i].trim().isEmpty) continue;
            values[line] = results[i];
            await cache?.write(_bookHash, key(line), results[i],
                revision: cacheRevision!);
            if (!valid()) return null;
          }
        }
      }
      if (parallel) return [for (final line in parts) values[line]];
      if (parts.every(values.containsKey)) {
        return [for (final line in parts) values[line]!];
      }
    }

    if (cachedOnly) return null;
    final result = await provider.translateParagraph(text, from, to,
        sentences: aligned ? null : parts);
    if (!valid()) return null;
    if (result != null && (result is! String || result.trim().isNotEmpty)) {
      await cache?.write(_bookHash, digest, result, revision: cacheRevision!);
    }
    return valid() ? result : null;
  }
}
