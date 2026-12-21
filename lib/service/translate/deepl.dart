import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/config/service_endpoint.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/service/config/config_item.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';

const _deeplApiUrl = 'https://api-free.deepl.com/v2/translate';

class DeepLTranslateProvider extends ApiTranslateProvider {
  @override
  TranslateService get service => TranslateService.deepl;

  /// DeepL uses uppercase language codes (e.g., ZH, EN, JA).
  @override
  String mapLanguageCode(LangListEnum lang) {
    const Map<String, String> codeMap = {
      'zh-CN': 'ZH',
      'zh-TW': 'ZH',
      'en': 'EN',
      'ja': 'JA',
      'de': 'DE',
      'fr': 'FR',
      'es': 'ES',
      'it': 'IT',
      'nl': 'NL',
      'pl': 'PL',
      'pt': 'PT',
      'ru': 'RU',
    };
    return codeMap[lang.code] ?? lang.code.toUpperCase();
  }

  @override
  String getLabel(BuildContext context) => L10n.of(context).translateDeepL;

  @override
  Future<List<String>?> translateSentences(
    List<String> sentences,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
  }) async {
    if (sentences.length > 50) return null;
    final config = getConfig();
    final apiKey = config['api_key'];
    if (apiKey is! String || apiKey.trim().isEmpty) {
      throw Exception('Invalid DeepL API key');
    }
    final url = config['api_url'] ?? _deeplApiUrl;
    if (url is! String || !validServiceAddress(url)) {
      throw const FormatException('Invalid DeepL URL');
    }
    final response = await client.post(
      url.trim(),
      data: {
        'text': sentences,
        if (contextText != null) 'context': contextText,
        'target_lang': mapLanguageCode(to),
        if (from != LangListEnum.auto) 'source_lang': mapLanguageCode(from),
      },
      options: Options(
          followRedirects: false,
          headers: {'Authorization': 'DeepL-Auth-Key $apiKey'}),
    );
    if (response.data case {'translations': List rows}) {
      return [
        for (final row in rows)
          if (row case {'text': String text}) text else '',
      ];
    }
    return null;
  }

  @override
  List<ConfigItem> getConfigItems(BuildContext context) {
    return [
      ConfigItem(
        key: 'tip',
        label: L10n.of(context).translateTip,
        type: ConfigItemType.tip,
        defaultValue: L10n.of(context).translateDeepLHelpText,
        link: 'https://anx.anxcye.com/docs/translate/deepl',
      ),
      ConfigItem(
        key: 'api_url',
        label: 'DeepL API URL',
        type: ConfigItemType.text,
        defaultValue: _deeplApiUrl,
      ),
      ConfigItem(
        key: 'api_key',
        label: 'DeepL API Key',
        description: L10n.of(context).deeplKeyTip,
        type: ConfigItemType.password,
        defaultValue: '',
      ),
    ];
  }

  @override
  Map<String, dynamic> getConfig() {
    final config = Prefs().getTranslateServiceConfig(service);
    return config ?? {'api_key': '', 'api_url': _deeplApiUrl};
  }

  @override
  void saveConfig(Map<String, dynamic> config) {
    Prefs().saveTranslateServiceConfig(service, config);
  }
}
