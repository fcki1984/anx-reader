import 'dart:convert';

import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const sources = [
    BookPassage(
        text:
            'On a first reading of a difficult text, keep going. Revisit the hard passages later.',
        chapter: 'Method',
        locator: 'a')
  ];
  const draft = 'Never stop [1]. Never revisit a book.';
  const correction = {
    'kind': 'revise',
    'readerLine': 1,
    'text': 'The advice is for a first reading.',
    'quote': 'On a first reading of a difficult text, keep going.',
    'id': 1
  };
  const question = {
    'kind': 'question',
    'text': 'What should you return to?',
    'quote': 'Revisit the hard passages later.',
    'id': 1
  };

  CheckedAnswer check(List<Object> claims) =>
      checkBookAnswer(jsonEncode({'claims': claims}), sources,
          task: ReadingTask.retell,
          retelling: draft,
          feedbackLabel: (k) => k.name.toUpperCase());

  test(
      'a correction is anchored to both texts, with a separate follow-up quote',
      () {
    final answer = check([correction, question]);
    expect(answer.status, EvidenceStatus.supported);
    expect(answer.text, contains('REVISE · “Never stop ［1］.”'));
    final links = citationParts(answer.text, 1)
        .where((part) => part.index != null)
        .toList();
    expect(links.map((p) => p.claim), [0, 1]);
    expect(links.map((p) => answer.citations[p.claim!].quote(sources.first)),
        [correction['quote'], question['quote']]);
  });

  test(
      'a made-up retelling, invented evidence, scores and empty praise are rejected',
      () {
    for (final claims in [
      [
        {...correction, 'readerLine': 3}
      ],
      [
        {...correction, 'readerLine': 0}
      ],
      [
        {...correction, 'quote': 'Never stop [1]'}
      ],
      [
        {...correction, 'kind': 'grade'}
      ],
      [
        {...question, 'kind': 'match'}
      ],
      [question],
      [correction, correction],
      [
        correction,
        {...question, 'readerLine': '1'}
      ],
      [
        correction,
        {...question, 'id': 9}
      ],
    ]) {
      expect(check(claims).status, EvidenceStatus.invalid,
          reason: claims.toString());
    }
    expect(check([]).status, EvidenceStatus.insufficient);
    expect(
        check([
          {...correction, 'kind': 'match'}
        ]).status,
        EvidenceStatus.supported);
    expect(
        check([
          {...question, 'kind': 'missing'}
        ]).status,
        EvidenceStatus.supported);
  });

  test(
      'the application uses the requested sentence and rejects mere repetition',
      () {
    final answer = check([
      {
        ...correction,
        'readerLine': 2,
        'feedback': 'The original recommends revisiting difficult passages.'
      }
    ]);
    expect(answer.text, contains('“Never revisit a book.”'));
    expect(answer.text, contains('recommends revisiting'));
    expect(
        check([
          {...correction, 'feedback': 'Never stop [1]'}
        ]).status,
        EvidenceStatus.invalid);
    expect(
        check([
          {...correction, 'readerLine': 2, 'feedback': 'Never revisit a book'}
        ]).status,
        EvidenceStatus.invalid);
    final prompt = bookQuestion('Check', sources, 'zh-CN',
        task: ReadingTask.retell, retelling: '第一句。第二句！');
    expect(prompt, contains('"1":"第一句。","2":"第二句！"'));
  });

  test('close reading distinguishes examples, reasoning and uncertainty', () {
    for (final (task, focus) in [
      (ReadingTask.concept, 'definition from an example'),
      (ReadingTask.argument, 'Do not invent a premise'),
      (ReadingTask.challenge, 'fair question'),
      (ReadingTask.retell, 'readerLine'),
    ]) {
      final prompt = bookQuestion('Explain', sources, 'en',
          task: task, highlight: 'keep going');
      expect(prompt, contains(focus));
      expect(prompt, contains('"readerHighlight":"keep going"'));
      expect(prompt, contains('negation'));
      final chinese = bookQuestion('细读', sources, 'zh-CN', task: task);
      expect(
          chinese,
          contains(switch (task) {
            ReadingTask.concept => '适用条件',
            ReadingTask.argument => '结论',
            ReadingTask.challenge => '疑问句',
            ReadingTask.retell => '近义词',
            _ => throw StateError('unexpected action'),
          }));
    }
    expect(
        checkBookAnswer(
                jsonEncode({'claims': List.filled(4, question)}), sources,
                task: ReadingTask.concept)
            .status,
        EvidenceStatus.invalid);
  });
}
