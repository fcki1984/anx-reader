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
  CloudTranslateProvider(this.service, {this.bookKey, this.current})
      : _scope = scope;
  @override
  final TranslateService service;
  final String? bookKey;
  final bool Function()? current;
  final String? _scope;
  static String? get scope => CloudServiceProfile.scope('translate');
  static String? get providerName =>
      CloudServiceProfile.selected('translate')?['provider'] as String?;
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
  String getLabel(BuildContext context) =>
      '${L10n.of(context).cloudServicesTitle} · $providerName';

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
      if (aiDisabled) throw const CloudServiceException('disabled');
      if (_scope == null || scope != _scope || current?.call() == false) {
        throw StateError('Translation settings changed');
      }
    }

    check();
    final client = CloudServiceProfile.client('translate');
    final provider = providerName;
    for (var start = 0; start < sentences.length; start += 32) {
      check();
      final batch = sentences.skip(start).take(32).toList();
      final body = await client.post('/api/translate', {
        'texts': batch,
        'provider': provider,
        'sourceLang': from == LangListEnum.auto ? 'auto' : from.code,
        'targetLang': to.code,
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
