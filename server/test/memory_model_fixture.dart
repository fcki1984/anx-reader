import 'dart:convert';

/// Explicit replies for the synthetic provider. None of these topic names,
/// examples or language mappings are part of the production classifier.
String fixtureExtraction(List sentences, {List? memories}) {
  final facts = <Map>[];
  for (final (index, sentence) in sentences.indexed) {
    final (topic, scope, value, correction) = switch (sentence) {
      '我喜欢用英语回答！' || 'I prefer answers in English.' || '我喜欢英文回答。' => (
          'reply.language',
          'global',
          'en',
          false
        ),
      '以后请改用英文回答。' => ('reply.language', 'global', 'en', true),
      '我不再喜欢英文回答。' => ('reply.language', 'global', 'not-en', true),
      '以后请改用中文回答。' || '以后回复请改为中文。' || '请以后用中文回答。' => (
          'reply.language',
          'global',
          'zh',
          true
        ),
      '以后请改用日文回答。' => ('reply.language', 'global', 'ja', true),
      '我喜欢中文回答。' => ('reply.language', 'global', 'zh', false),
      '读小说时，我喜欢英文回答。' => ('reply.language', 'fiction', 'en', false),
      '读小说时，我喜欢中文回答。' => ('reply.language', 'fiction', 'zh', false),
      '读小说时，以后请改用中文回答。' => ('reply.language', 'fiction', 'zh', true),
      '我喜欢简洁回答。' => ('reply.length', 'global', 'brief', false),
      '以后请详细回答。' => ('reply.length', 'global', 'long', true),
      '读英文小说时，我不喜欢逐句翻译。' => ('translation', 'fiction', 'no', false),
      '我喜欢逐句翻译。' => ('translation', 'global', 'yes', false),
      '我不再喜欢逐句翻译。' => ('translation', 'global', 'no', true),
      _ => ('test.$sentence', 'global', 'yes', false),
    };
    facts.add({
      'index': index,
      'topic': topic,
      'scope': scope,
      'value': value,
      'correction': correction,
      if (memories != null) ...fixtureRelation(sentence, correction, memories),
    });
  }
  return jsonEncode({'facts': facts});
}

Map fixtureRelation(String text, bool correction, List memories) {
  final i = memories.indexOf(text);
  if (i >= 0) return {'relation': 'same', 'memory': i};
  if (correction && memories.isNotEmpty) {
    return {
      'relation': 'replace',
      'memory': 0,
      'replace_quote': memories.first
    };
  }
  return {'relation': 'new'};
}

String fixtureComparison(Map request) {
  final facts = request['facts'] as List;
  return jsonEncode({
    'decisions': [
      for (final (i, fact) in facts.indexed)
        {
          'index': i,
          ...fixtureRelation(
              fact['text'], fact['correction'], request['memories'])
        }
    ],
  });
}
