import 'package:anx_reader/service/book_index/local_tokenizer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const instruction = '为这个句子生成表示以用于检索相关文章：';
  final bge = LocalTokenizer.fromJson({
    'normalizer': {
      'type': 'BertNormalizer',
      'lowercase': false,
      'clean_text': true,
      'handle_chinese_chars': true,
    },
    'pre_tokenizer': {'type': 'BertPreTokenizer'},
    'post_processor': {
      'type': 'BertProcessing',
      'cls': ['[CLS]', 101],
      'sep': ['[SEP]', 102],
    },
    'model': {
      'type': 'WordPiece',
      'unk_token': '[UNK]',
      'continuing_subword_prefix': '##',
      'max_input_chars_per_word': 100,
      'vocab': {
        '[UNK]': 100,
        '[CLS]': 101,
        '[SEP]': 102,
        '中': 704,
        'mu': 11677,
        '##ch': 8370,
        for (final (i, char) in instruction.split('').indexed) char: i,
      },
    },
  }, isE5: false);

  const pieces = [
    '<s>',
    '<pad>',
    '</s>',
    '<unk>',
    '▁',
    '▁que',
    'ry',
    ':',
    '▁passage',
    '▁Hello',
    '世界',
    '世',
    '界',
  ];
  final e5 = LocalTokenizer.fromJson({
    'added_tokens': [
      for (var i = 0; i < 4; i++)
        {'id': i, 'content': pieces[i], 'special': true, 'normalized': false},
    ],
    'pre_tokenizer': {
      'type': 'Metaspace',
      'replacement': '▁',
      'add_prefix_space': true,
    },
    'model': {
      'type': 'Unigram',
      'unk_id': 3,
      'vocab': [
        for (final piece in pieces) [piece, -1.0],
      ],
    },
  }, isE5: true);

  test('BGE preserves case and adds the instruction only to queries', () {
    expect(bge.encode('much Much 中', query: false).single,
        [101, 11677, 8370, 100, 704, 102]);
    expect(bge.encode('中', query: true).single, [
      101,
      for (var i = 0; i < instruction.length; i++) i,
      704,
      102,
    ]);
  });

  test('E5 uses distinct prefixes and keeps the final metaspace', () {
    expect(
        e5.encode('Hello 世界', query: true).single, [0, 5, 6, 7, 9, 4, 10, 2]);
    expect(
        e5.encode('Hello 世界 ', query: false).single, [0, 8, 7, 9, 4, 10, 4, 2]);
  });

  test('BGE preserves a full block and the final token of the next block', () {
    final block = '中' * 510;
    expect(bge.encode(block, query: false).single, hasLength(512));
    final chunks = bge.encode('${block}mu', query: false);
    expect(chunks, [
      [101, ...List.filled(510, 704), 102],
      [101, 11677, 102],
    ]);
  });

  test('E5 repeats query markers and keeps the entire body across blocks', () {
    final chunks = e5.encode('世界' * 1014, query: true);
    expect(chunks.map((ids) => ids.length), [512, 512, 6]);
    for (final chunk in chunks) {
      expect(chunk.take(4), [0, 5, 6, 7]);
      expect(chunk.last, 2);
    }
    expect(chunks.expand((ids) => ids.getRange(4, ids.length - 1)).toList(),
        [4, ...List.filled(1014, 10)]);
  });
}
