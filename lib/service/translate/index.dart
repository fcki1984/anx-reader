import 'dart:core';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/config/config_item.dart';
import 'package:anx_reader/service/translate/ai.dart';
import 'package:anx_reader/service/translate/cloud_translate.dart';
import 'package:anx_reader/service/translate/deepl.dart';
import 'package:anx_reader/service/translate/google_api.dart';
import 'package:anx_reader/service/translate/microsoft_api.dart';
import 'package:anx_reader/service/translate/web_view.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

enum TranslateService {
  bingWeb,
  googleWeb,
  microsoftApi,
  googleApi,
  deepl,
  ai;

  TranslateServiceProvider get provider {
    switch (this) {
      case TranslateService.bingWeb:
        return BingWebTranslateProvider();
      case TranslateService.googleWeb:
        return GoogleWebTranslateProvider();
      case TranslateService.microsoftApi:
        return MicrosoftApiTranslateProvider();
      case TranslateService.googleApi:
        return GoogleApiTranslateProvider();
      case TranslateService.deepl:
        return DeepLTranslateProvider();
      case TranslateService.ai:
        return AiTranslateProvider();
    }
  }

  TranslateServiceProvider get effectiveProvider =>
      CloudTranslateProvider.scope == null
          ? provider
          : CloudTranslateProvider(this);

  /// Get the display label from the provider.
  String getLabel(BuildContext context) => provider.getLabel(context);

  /// Check if the service is a WebView provider.
  bool get isWebView => provider is WebViewTranslateProvider;

  // WebDAV can select a service this device has explicitly removed. Its
  // name still belongs in the picker, but it may not receive any text.
  bool get isRemoved => Prefs().removedTranslationServices.contains(name);

  static List<TranslateService> get activeValues => values
      .where((e) => e != TranslateService.ai || EnvVar.enableAIFeature)
      .toList();
}

TranslateService getTranslateService(String name) {
  if (name == 'microsoft') {
    return TranslateService.microsoftApi;
  }

  try {
    return TranslateService.values.firstWhere((e) => e.name == name);
  } catch (e) {
    return TranslateService.bingWeb;
  }
}

/// Base class for all translation service providers.
/// Subclasses must implement [service], [label], [translate], and [translateStream].
abstract class TranslateServiceProvider {
  TranslateServiceProvider({this.isCurrent});

  /// Check before a fallback or retry so a superseded request cannot send
  /// old glossary entries after the user has edited them.
  final bool Function()? isCurrent;

  /// The service enum value this provider corresponds to.
  TranslateService get service;

  /// The display label for this service.
  String getLabel(BuildContext context);

  /// Override this method if the service uses a different code format.
  /// Default implementation returns [lang.code].
  String mapLanguageCode(LangListEnum lang) => lang.code;

  /// Get the configuration items for this service.
  List<ConfigItem> getConfigItems(BuildContext context) {
    return [];
  }

  /// Returns the widget for displaying the translation result.
  Widget translate(
    String text,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
  });

  /// Returns a stream of translation results.
  Stream<String> translateStream(
    String text,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
    bool isFullText = false,
  });

  /// EPUB accepts either a complete, aligned list or a single paragraph.
  /// Only retry as a paragraph on an alignment failure. A transport error
  /// must not fan out into more requests for the same text.
  Future<Object?> translateParagraph(
    String text,
    LangListEnum from,
    LangListEnum to, {
    List<String>? sentences,
  }) async {
    if (sentences != null && sentences.length > 1) {
      final result = await translateSentences(
        sentences,
        from,
        to,
        contextText: text,
      );
      if (isCurrent?.call() == false) return null;
      if (result != null &&
          result.length == sentences.length &&
          result.every((s) => s.trim().isNotEmpty)) {
        return result;
      }
    }
    return translateTextOnly(text, from, to, isFullText: true);
  }

  /// Return null if this batch cannot be aligned to the original sentences.
  Future<List<String>?> translateSentences(
    List<String> sentences,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
  }) async =>
      null;

  /// Translate text only (no widget), with retry logic.
  Future<String> translateTextOnly(
    String text,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
    bool isFullText = false,
  }) async {
    const int maxRetries = 2;

    for (int attempt = 0; attempt <= maxRetries; attempt++) {
      if (isCurrent?.call() == false) return '';
      try {
        String? lastResult;
        await for (String result in translateStream(
          text,
          from,
          to,
          contextText: contextText,
          isFullText: isFullText,
        )) {
          lastResult = result;
        }

        if (lastResult != null &&
            lastResult.trim().isNotEmpty &&
            lastResult != '...') {
          return lastResult;
        }

        throw Exception(
            'Translation returned no valid result: ${lastResult ?? 'No result'}');
      } catch (e) {
        if (attempt < maxRetries) {
          AnxLog.warning(
              'Translation attempt ${attempt + 1} failed (${e.runtimeType}). Retrying...');
          await Future.delayed(Duration(milliseconds: 100 * (attempt + 1)));
          continue;
        } else {
          throw Exception(
              'Translation failed after ${maxRetries + 1} attempts (${e.runtimeType})');
        }
      }
    }

    throw Exception('Translation failed after all retry attempts');
  }

  /// Returns the current configuration.
  Map<String, dynamic> getConfig() => {};

  /// Saves the configuration.
  void saveConfig(Map<String, dynamic> config) {}

  /// Helper to convert a stream to a widget with copy button.
  Widget convertStreamToWidget(Stream<String> stream) {
    return StreamBuilder<String>(
      stream: stream,
      builder: (context, snapshot) {
        Widget content() {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Text('...');
          } else if (snapshot.hasError) {
            // Network errors may include a URL, credentials or response body.
            return Text(L10n.of(context).readerTranslationMissing);
          } else if (snapshot.hasData) {
            return Text(snapshot.data!);
          } else {
            return const Text('');
          }
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            content(),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                    onPressed: snapshot.hasData && snapshot.data!.isNotEmpty
                        ? () => Clipboard.setData(
                            ClipboardData(text: snapshot.data!))
                        : null,
                    child: Text(L10n.of(context).commonCopy))
              ],
            )
          ],
        );
      },
    );
  }
}

/// Cloud translation APIs accept an ordered array for both single and
/// multi-sentence requests.
abstract class ApiTranslateProvider extends TranslateServiceProvider {
  late final Dio client = Dio();

  @override
  Widget translate(
    String text,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
  }) =>
      convertStreamToWidget(translateStream(text, from, to));

  @override
  Stream<String> translateStream(
    String text,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
    bool isFullText = false,
  }) async* {
    yield '...';
    final result = await translateSentences([text], from, to);
    if (result == null || result.length != 1) {
      throw const FormatException('Unexpected translation response');
    }
    yield result.single;
  }
}

// ============================================================================
// Helper functions (use service.provider instead of TranslateFactory)
// ============================================================================

Widget translateText(String text,
    {TranslateService? service, String? contextText}) {
  service ??= Prefs().translateService;
  if (CloudTranslateProvider.scope == null && service.isRemoved) {
    return Builder(
        builder: (context) => Text(L10n.of(context).readerTranslationMissing));
  }
  final from = Prefs().translateFrom;
  final to = Prefs().translateTo;

  return service.effectiveProvider.translate(
    text,
    from,
    to,
    contextText: contextText,
  );
}

List<ConfigItem> getTranslateServiceConfigItems(
    BuildContext context, TranslateService service) {
  return service.provider.getConfigItems(context);
}

Map<String, dynamic> getTranslateServiceConfig(TranslateService service) {
  return service.provider.getConfig();
}

void saveTranslateServiceConfig(
    TranslateService service, Map<String, dynamic> config) {
  return service.provider.saveConfig(config);
}

Future<String> translateTextOnly(String text,
    {TranslateService? service, String? contextText}) async {
  service ??= Prefs().translateService;
  if (CloudTranslateProvider.scope == null && service.isRemoved) {
    throw StateError('Translation service removed');
  }
  final from = Prefs().translateFrom;
  final to = Prefs().translateTo;

  return await service.effectiveProvider.translateTextOnly(
    text,
    from,
    to,
    contextText: contextText,
  );
}
