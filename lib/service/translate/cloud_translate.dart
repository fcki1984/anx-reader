import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:flutter/widgets.dart';

/// Bind the whole request (including every batch) to the service selected
/// before the reader's debounce or cache lookup.
class CloudTranslateProvider extends ApiTranslateProvider {
  CloudTranslateProvider(this.service, {this.bookKey, this.current, this.fullText = false})
      : _scope = scope;
  @override
  final TranslateService service;
  final String? bookKey;
  final bool fullText;
  final bool Function()? current;
  final String? _scope;
  static String? get scope => CloudServiceProfile.scope('translate');
  static CloudServiceConfig? config({bool fullText = false}) {
    final service = CloudServiceProfile.selected('translate');
    return fullText ? service : service?['selection'] as CloudServiceConfig? ?? service;
  }
  static String? get providerName => config()?['provider'] as String?;
  static String? language(String key, {required bool fullText}) =>
      config(fullText: fullText)?[key] as String?;
  static String languageCode(LangListEnum value,
      {required bool source, required bool fullText}) {
    if (source && value == LangListEnum.auto) return 'auto';
    if (value != LangListEnum.english && value != LangListEnum.auto) {
      return value.code;
    }
    final choice = Prefs().translationLanguage(source: source, fullText: fullText);
    return value == choice.value || value == LangListEnum.auto
        ? choice.code
        : value.code;
  }
  static bool get aiDisabled =>
      providerName == 'ai' && !isAiScenarioEnabled(AiScenario.translate);
  static String? get _autoScope =>
      scope ??
      (Prefs().translateService == TranslateService.ai
          ? CloudServiceProfile.scope('ai')
          : null);
  static const _autoKey = 'localSyncAccount.cloudAutoTranslateSelection';
  static bool get autoSelection {
    final active = _autoScope;
    return active == null
        ? Prefs().autoTranslateSelection
        : Prefs().prefs.get(_autoKey) == active;
  }

  static Future<void> setAutoSelection(bool enabled) async {
    final active = _autoScope;
    if (active == null) {
      Prefs().autoTranslateSelection = enabled;
    } else if (enabled) {
      await Prefs().prefs.setString(_autoKey, active);
    } else {
      await Prefs().prefs.remove(_autoKey);
    }
  }

  @override
  String getLabel(BuildContext context) {
    final l = L10n.of(context);
    final active = config(fullText: fullText);
    if (active == null || active['available'] == false) return l.cloudServicesUnavailable;
    return [l.cloudServicesTitle, active['provider'],
      if ((active['effectiveModel'] as String? ?? '').isNotEmpty) active['effectiveModel']].join(' · ');
  }

  @override
  Future<String> translateTextOnly(
          String text, LangListEnum from, LangListEnum to,
          {String? contextText, bool isFullText = false}) async =>
      (await translateSentences([text], from, to)).single;

  @override
  Future<List<String>> translateSentences(
      List<String> sentences, LangListEnum from, LangListEnum to,
      {String? contextText}) async {
    final result = <String>[];
    void check() {
      final destination = config(fullText: fullText);
      if (destination?['available'] == false ||
          destination?['provider'] == 'ai' && !isAiScenarioEnabled(AiScenario.translate)) {
        throw const CloudServiceException('disabled');
      }
      if (_scope == null || scope != _scope || current?.call() == false) {
        throw StateError('Translation settings changed');
      }
    }

    check();
    final client = CloudServiceProfile.client('translate');
    final provider = config(fullText: fullText)?['provider'];
    final source = languageCode(from, source: true, fullText: fullText);
    final target = languageCode(to, source: false, fullText: fullText);
    for (var start = 0; start < sentences.length; start += 32) {
      check();
      final batch = sentences.skip(start).take(32).toList();
      final body = await client.post('/api/translate', {
        'texts': batch,
        'provider': provider,
        if (!fullText) 'usage': 'selection',
        'sourceLang': source,
        'targetLang': target,
        // Books without a file hash use a local ID and file path internally.
        // Never send that path to the cloud.
        if (bookKey case final String key)
          'bookKey': key.startsWith('md5:') ? key : readingDigest(key),
      });
      check();
      final lines = body['translations'];
      if (lines is! List ||
          lines.length != batch.length ||
          lines.any((line) => line is! String || line.trim().isEmpty)) {
        throw const FormatException('Invalid cloud translation');
      }
      result.addAll(lines.cast<String>());
    }
    return result;
  }
}
