import 'dart:convert';
import 'dart:math';

import 'package:dart_bert_tokenizer/dart_bert_tokenizer.dart';
import 'package:dart_sentencepiece_tokenizer/dart_sentencepiece_tokenizer.dart';

/// Tokenizes inputs for BGE-small-zh-v1.5 and multilingual-E5-small.
class LocalTokenizer {
  LocalTokenizer._(this._encode, this._queryPrefix, this._passagePrefix);

  factory LocalTokenizer.fromJson(
    Map<String, dynamic> json, {
    required bool isE5,
  }) {
    // Keep the entire sequence until we split it into model-sized inputs.
    final config = {...json, 'truncation': null, 'padding': null};
    if (isE5) {
      // E5 pieces never span a space. Keeping the metaspace markers together
      // also preserves a final space that the Dart splitter would discard.
      config['pre_tokenizer'] = {
        ...json['pre_tokenizer'] as Map<String, dynamic>,
        'split': false,
      };
      final tokenizer = HuggingFaceTokenizerLoader.fromMap(config);
      return LocalTokenizer._(
        (text) => tokenizer.encode(text, addSpecialTokens: true).ids,
        'query: ',
        'passage: ',
      );
    }

    final tokenizer = WordPieceTokenizer.fromTokenizerJsonString(
      jsonEncode(config),
    );
    return LocalTokenizer._(
      (text) => tokenizer.encode(text, addSpecialTokens: true).ids,
      '为这个句子生成表示以用于检索相关文章：',
      '',
    );
  }

  static const _maxTokens = 512;
  final List<int> Function(String) _encode;
  final String _queryPrefix;
  final String _passagePrefix;

  List<List<int>> encode(String text, {required bool query}) {
    final prefix = query ? _queryPrefix : _passagePrefix;
    final ids = _encode(prefix + text);
    if (ids.length <= _maxTokens) return [ids];

    // The E5 separator space belongs to the first content token. Repeat
    // only the start marker and instruction, then append one end marker.
    final header = _encode(prefix.trimRight()).length - 1;
    final capacity = _maxTokens - header - 1;
    final end = ids.length - 1;
    return [
      for (var i = header; i < end; i += capacity)
        [
          ...ids.take(header),
          ...ids.getRange(i, min(i + capacity, end)),
          ids.last,
        ],
    ];
  }
}
