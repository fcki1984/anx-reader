import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/config/config_item.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';

const _urlMicrosoftApi =
    'https://api.cognitive.microsofttranslator.com/translate';

class MicrosoftApiTranslateProvider extends ApiTranslateProvider {
  @override
  TranslateService get service => TranslateService.microsoftApi;

  @override
  String getLabel(BuildContext context) =>
      L10n.of(context).translateMicrosoftAzure;

  @override
  Future<List<String>?> translateSentences(
    List<String> sentences,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
  }) async {
    if (sentences.length > 1000) return null;
    final config = getConfig();
    final apiKey = config['api_key'];
    final region = config['region']?.toString() ?? '';
    if (apiKey is! String || apiKey.trim().isEmpty) {
      throw Exception('Please set Microsoft API Key in settings');
    }
    final response = await client.post(
      _urlMicrosoftApi,
      queryParameters: {
        'api-version': '3.0',
        if (from != LangListEnum.auto) 'from': mapLanguageCode(from),
        'to': mapLanguageCode(to),
      },
      data: [
        for (final sentence in sentences) {'Text': sentence}
      ],
      options: Options(headers: {
        'Ocp-Apim-Subscription-Key': apiKey,
        if (region.isNotEmpty) 'Ocp-Apim-Subscription-Region': region,
      }),
    );
    final rows = response.data;
    if (rows is! List) return null;
    return [
      for (final row in rows)
        if (row case {'translations': [{'text': String text}]}) text else '',
    ];
  }

  @override
  List<ConfigItem> getConfigItems(BuildContext context) {
    return [
      ConfigItem(
        key: 'tip',
        label: L10n.of(context).translateTip,
        type: ConfigItemType.tip,
        defaultValue: L10n.of(context).translateAzureHelpText,
        link: 'https://anx.anxcye.com/docs/translate/azure',
      ),
      ConfigItem(
        key: 'api_key',
        label: 'API Key',
        description: L10n.of(context).translateAzureApiKeyDescription,
        type: ConfigItemType.password,
        defaultValue: '',
      ),
      ConfigItem(
        key: 'region',
        label: 'Region',
        description: L10n.of(context).translateAzureRegionDescription,
        type: ConfigItemType.text,
        defaultValue: 'global',
      ),
    ];
  }

  @override
  Map<String, dynamic> getConfig() {
    final config = Prefs().getTranslateServiceConfig(service);
    return config ?? {'api_key': '', 'region': 'global'};
  }

  @override
  void saveConfig(Map<String, dynamic> config) {
    Prefs().saveTranslateServiceConfig(service, config);
  }
}
