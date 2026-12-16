import 'dart:convert';

import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/service/translate/translation_template.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/config/config_item.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:flutter/material.dart';
import 'package:langchain_core/chat_models.dart';

class AiTranslateProvider extends TranslateServiceProvider {
  AiTranslateProvider(
      {this.glossary = const {}, this.template, super.isCurrent});

  final TranslationTemplate? template;

  final Map<String, String> glossary;

  // Avoid matching Ann in Anna, while allowing names next to CJK text.
  static final _word = RegExp(
    r'[\p{Script=Latin}\p{Script=Greek}\p{Script=Cyrillic}\p{N}\p{M}_]',
    unicode: true,
  );

  bool _containsTerm(String source, String term) => term.allMatches(source).any(
        (m) =>
            !(m.start > 0 &&
                _word.hasMatch(source[m.start - 1]) &&
                _word.hasMatch(term[0])) &&
            !(m.end < source.length &&
                _word.hasMatch(source[m.end]) &&
                _word.hasMatch(term[term.length - 1])),
      );

  String _prompt(String text, LangListEnum from, LangListEnum to,
      {List<String>? sentences}) {
    final matches = {
      for (final entry in glossary.entries)
        if ((sentences ?? [text]).any((s) => _containsTerm(s, entry.key)))
          entry.key: entry.value,
    };
    return (template ?? TranslationTemplate.current()).render(
      text,
      from,
      to,
      glossary: matches,
      sentences: sentences,
    );
  }

  @override
  TranslateService get service => TranslateService.ai;

  @override
  String getLabel(BuildContext context) => L10n.of(context).navBarAI;

  /// AI translation uses native language names (e.g., "简体中文", "English")
  /// instead of ISO codes for better prompt understanding.
  @override
  String mapLanguageCode(LangListEnum lang) => lang.nativeName;

  @override
  Widget translate(
    String text,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
    bool isFullText = false,
  }) {
    return convertStreamToWidget(translateStream(text, from, to,
        contextText: contextText, isFullText: isFullText));
  }

  @override
  Stream<String> translateStream(
    String text,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
    bool isFullText = false,
  }) async* {
    try {
      await for (final result in aiGenerateStream(
        [ChatMessage.humanText(_prompt(text, from, to))],
        scenario: AiScenario.translate,
        isCurrent: isCurrent,
      )) {
        yield splitReasoningEnvelope(result).answerContent;
      }
    } catch (e) {
      if (isFullText) rethrow;
      yield L10n.of(navigatorKey.currentContext!).translateError + e.toString();
    }
  }

  @override
  Future<List<String>?> translateSentences(
    List<String> sentences,
    LangListEnum from,
    LangListEnum to, {
    String? contextText,
  }) async {
    final response = await aiGenerateStream([
      ChatMessage.humanText(_prompt('', from, to, sentences: sentences)),
    ], scenario: AiScenario.translate, isCurrent: isCurrent)
        .last;
    final answer = splitReasoningEnvelope(response).answerContent.trim();
    final fenced =
        RegExp(r'^```(?:json)?\s*([\s\S]*?)\s*```$', caseSensitive: false)
            .firstMatch(answer);
    try {
      final rows = jsonDecode(fenced?.group(1) ?? answer);
      if (rows is! List || rows.length != sentences.length) return null;
      final result = <String>[];
      for (final (i, row) in rows.indexed) {
        if (row case [int id, String text] when id == i + 1) {
          result.add(text.trim());
        } else {
          return null;
        }
      }
      return result;
    } on FormatException {
      return null;
    }
  }

  @override
  List<ConfigItem> getConfigItems(BuildContext context) {
    return [
      ConfigItem(
        key: 'tip',
        label: 'Tip',
        type: ConfigItemType.tip,
        defaultValue: L10n.of(context).settingsTranslateAiTip,
      ),
    ];
  }
}
