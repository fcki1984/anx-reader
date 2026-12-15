import 'dart:convert';

import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/topic_record.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';

void main() {
  const x = BookPassage(
      chapter: 'One', locator: 'same', text: 'Seek the common good.');
  const y = BookPassage(
      chapter: 'One', locator: 'same', text: 'Protect individual liberty.');
  final a = (title: 'Politics', fingerprint: 'a' * 32);
  final b = (title: 'Civil rights', fingerprint: 'b' * 32);
  const question = 'What is freedom?';
  Map<String, Object> selection(CitationBook book, BookPassage passage) => {
        'title': book.title,
        'fingerprint': book.fingerprint,
        'term': 'A term',
        'anchors': [
          {'locator': passage.locator, 'digest': BookCitation.hash(passage)}
        ]
      };
  final snapshot = {
    'version': 1,
    'id': '00000000-0000-0000-0000-000000000001',
    'time': 10000000,
    'question': question,
    'chat': '123',
    'thoughts': 'Look for exceptions',
    'a': selection(a, x),
    'b': selection(b, y)
  };

  test('legacy readings link to the original chat and verified pair only', () {
    final entry = AiChatHistoryEntry(
        id: '123',
        createdAt: 123,
        updatedAt: 123,
        serviceId: 'p',
        model: 'test',
        messages: [
          ChatMessage.humanText('$question\n\nA · Politics\nB · Civil rights'),
          ChatMessage.ai('The authors disagree [1] [2].')
        ],
        completed: true,
        evidence: {
          1: BookEvidence(scope: 'whole', citations: [
            BookCitation.match(1, x, 'common good', source: a),
            BookCitation.match(2, y, 'individual liberty', source: b)
          ])
        });
    final raw = jsonEncode(entry.toJson());
    expect(raw, isNot(contains('individual liberty')));
    final loaded = AiChatHistoryEntry.fromSyncJson(jsonDecode(raw));
    final cites = loaded.evidence[1]!.citations;
    expect(cites.first.quote(y), isNull);
    expect(cites.last.quote(y), 'individual liberty');
    final record = TopicRecord.fromJson(snapshot);
    expect(record.includesChat(loaded), isTrue);
    expect(record.includesChat(loaded.copyWith(evidence: const {})), isFalse);
    expect(
        record.includesChat(loaded.copyWith(evidence: {
          1: BookEvidence(scope: 'whole', citations: [cites[0], cites[0]])
        })),
        isFalse);
    expect(
        record.includesChat(loaded.copyWith(messages: [
          ChatMessage.humanText('Changed question'),
          loaded.messages.last
        ])),
        isFalse);
  });

  test('local snapshots preserve private thoughts and reject unsafe data', () {
    final record = TopicRecord.fromJson(snapshot);
    expect(record.thoughts, 'Look for exceptions');
    expect(record.a.book, a);
    expect(record.b.anchors.single.digest, BookCitation.hash(y));
    expect(() => TopicRecord.fromJson({...snapshot, 'id': '../old'}),
        throwsFormatException);
    expect(() => TopicRecord.fromJson({...snapshot, 'b': snapshot['a']}),
        throwsFormatException);
    expect(
        () => TopicRecord.fromJson({
              ...snapshot,
              'a': {
                ...selection(a, x),
                'anchors': [
                  {'locator': 'same', 'digest': 'invalid'}
                ],
              }
            }),
        throwsFormatException);
  });

  test('single-book citations stay readable and corrupt identities fail closed',
      () {
    final old = BookCitation.match(1, x, 'common good');
    expect(old.toJson().containsKey('source'), isFalse);
    expect(BookCitation.fromJson(old.toJson()).quote(x), 'common good');
    expect(
        () => BookCitation.fromJson({
              ...old.toJson(),
              'source': {'title': 'Other'}
            }),
        throwsFormatException);
  });
}
