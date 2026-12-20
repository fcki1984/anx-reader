import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/config/config_item.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';

const _urlGoogleApi =
    'https://translation.googleapis.com/language/translate/v2';

class GoogleApiTranslateProvider extends ApiTranslateProvider {
  @override
  TranslateService get service => TranslateService.googleApi;

  @override
  String getLabel(BuildContext context) =>
      L10n.of(context).translateGoogleCloud;

  @override
  Future<List<String>?> translateSentences(
    List<String> sentences,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
  }) async {
    if (sentences.length > 128) return null;
    final apiKey = getConfig()['api_key'];
    if (apiKey is! String || apiKey.trim().isEmpty) {
      throw Exception('Please set Google API Key in settings');
    }
    final response = await client.post(
      _urlGoogleApi,
      queryParameters: {'key': apiKey},
      data: {
        'q': sentences,
        'target': mapLanguageCode(to),
        'format': 'text',
        if (from != LangListEnum.auto) 'source': mapLanguageCode(from),
      },
    );
    if (response.data case {'data': {'translations': List rows}}) {
      return [
        for (final row in rows)
          if (row case {'translatedText': String text}) text else '',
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
        defaultValue: L10n.of(context).translateGoogleHelpText,
        link: 'https://anx.anxcye.com/docs/translate/google',
      ),
      ConfigItem(
        key: 'api_key',
        label: 'API Key',
        description: L10n.of(context).translateGoogleApiKeyDescription,
        type: ConfigItemType.password,
        defaultValue: '',
      ),
    ];
  }

  @override
  Map<String, dynamic> getConfig() {
    final config = Prefs().getTranslateServiceConfig(service);
    return config ?? {'api_key': ''};
  }

  @override
  void saveConfig(Map<String, dynamic> config) {
    Prefs().saveTranslateServiceConfig(service, config);
  }
}
