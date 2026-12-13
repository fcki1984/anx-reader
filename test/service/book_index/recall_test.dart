import 'dart:convert';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:anx_reader/service/book_index/recall.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final person = RecallQuery(RecallKind.person, 'Ann', 'Annie,安妮、Ann');
  final concept = RecallQuery(RecallKind.concept, '检视阅读');
  test('matches complete names and aliases without treating them as regexes',
      () {
    expect(person.names, ['Ann', 'Annie', '安妮']);
    expect(person.match('Joanne met Anna'), isNull);
    expect(person.match('Anne and ann')![0], 'ann');
    expect(person.match('安妮在读书')![0], '安妮');
    expect(RecallQuery(RecallKind.person, 'J. Le').match('Jx Le'), isNull);
    expect(RecallQuery(RecallKind.person, 'J. Le').match('J.\nLe'), isNotNull);
    expect(() => RecallQuery(RecallKind.person, '  '), throwsFormatException);
    expect(() => RecallQuery(RecallKind.person, 'Ann', 'a,b,c,d,e,f'),
        throwsFormatException);
  });

  test(
      'use early, defining and later passages across chapters in reading order',
      () {
    final hits = List.generate(
        12,
        (i) => BookPassage(
            id: i,
            chapter: 'Part $i',
            locator: 'L$i',
            text: i == 2 ? '检视阅读是指在限定时间内阅读。' : '关于检视阅读的一些练习。'));
    final result = concept.sample([
      const BookPassage(chapter: 'Contents', text: '第四章 检视阅读', locator: 'TOC'),
      ...hits,
      const BookPassage(chapter: '索引', text: '检视阅读 54', locator: 'index'),
    ]);
    expect(result.count, 12);
    expect(result.passages, hasLength(6));
    expect(result.passages.map((p) => p.id), containsAllInOrder([0, 2, 11]));
    expect(concept.defines(hits[2].text), isTrue);
    expect(concept.defines('这就是所谓的另一种阅读。'), isFalse);
    final people = person.sample(List.generate(
        12,
        (i) => BookPassage(
            id: i, chapter: 'part', locator: 'P$i', text: 'Ann $i')));
    expect(people.passages.map((p) => p.id), containsAllInOrder([0, 10, 11]));
  });

  test(
      'exclude the current PDF page, unseen pages, unrelated books and unknown positions',
      () {
    final store = PassageStore(':memory:');
    addTearDown(store.close);
    final pages = [
      for (final (i, text) in [
        'Ann arrived',
        'Annie left',
        'Ann returned',
        'Ann in a later chapter'
      ].indexed)
        splitPdfText(text, i + 1).single
    ];
    store.replace('1:pdf', pages);
    store.replace('2:pdf', [splitPdfText('Ann in another book', 1).single]);
    expect(store.recall('1:pdf', 'bad', person), isNull);
    expect(store.recall('1:pdf', pages.first.locator, person)!.count, 0);
    final result = store.recall('1:pdf', pages[2].locator, person)!;
    expect(result.passages.map((p) => p.text), ['Ann arrived', 'Annie left']);
    expect(store.recall('1:pdf', pages[1].locator, person)!.count, 1);
  });

  test(
      'reject answers citing another person, clipped names, fabricated passages and invalid ids',
      () {
    const passages = [
      BookPassage(
          chapter: 'June',
          locator: 'L1',
          text: 'Aunt Anna called. The sun rose. Ann opened the window.')
    ];
    CheckedAnswer check(String quote, {int id = 1}) => checkBookAnswer(
        jsonEncode({
          'claims': [
            {'text': 'Ann opened a window.', 'id': id, 'quote': quote}
          ]
        }),
        passages,
        recall: person);
    expect(check('The sun rose.').status, EvidenceStatus.invalid);
    expect(check('Aunt Ann').status, EvidenceStatus.invalid);
    expect(check('Ann opened the letter.').status, EvidenceStatus.invalid);
    expect(
        check('Ann opened the window.', id: 2).status, EvidenceStatus.invalid);
    final valid = check('Ann opened the window.');
    expect(valid.status, EvidenceStatus.supported);
    expect(valid.citations.single.quote(passages.single),
        'Ann opened the window.');
    expect(checkBookAnswer('{"claims":[]}', passages, recall: person).status,
        EvidenceStatus.insufficient);
    expect(bookQuestion('Who?', passages, 'en', recall: person),
        contains('ambiguity'));
    expect(bookQuestion('What?', passages, 'en', recall: concept),
        contains('definition'));
  });
}
