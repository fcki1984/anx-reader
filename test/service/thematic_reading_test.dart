import 'dart:convert';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/thematic_reading.dart';
import 'package:anx_reader/service/ai/topic_record.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const x = BookPassage(
      chapter: 'One',
      locator: 'same',
      text: 'Seek the common good. Let citizens deliberate.');
  const y = BookPassage(
      chapter: 'One',
      locator: 'same',
      text: 'Protect individual liberty. Be wary of coercion.');
  final a = (book: (title: 'Politics', fingerprint: 'a' * 32), passages: [x]);
  final b =
      (book: (title: 'Civil rights', fingerprint: 'b' * 32), passages: [y]);
  final topic = ThematicReading('What is freedom?', a, b);
  const point = {
    'text': 'The accounts emphasize different aims.',
    'a': 1,
    'b': 1,
    'quoteA': 'the common good',
    'quoteB': 'individual liberty'
  };
  String reply(List<Object> points) => jsonEncode({'points': points});

  test('each comparison has two separately numbered, versioned citations', () {
    final points = topic.check(reply([
      point,
      {...point, 'quoteA': 'citizens deliberate', 'quoteB': 'wary of coercion'}
    ]));
    expect(points.last.b.number, 4);
    expect(points.first.a.source, a.book);
    expect(points.first.b.source, b.book);
    expect(points.first.a.quote(y), isNull);
    expect(points.last.a.quote(x), 'citizens deliberate');
    final entry = topic.history(
        AiProvider(
            id: 'p',
            title: 'Provider',
            model: 'test',
            url: 'http://localhost',
            protocol: AiProtocol.responses),
        points,
        'Reading');
    expect(entry.bookId, isNull);
    final raw = jsonEncode(entry.toJson());
    expect(raw, isNot(contains('citizens deliberate')));
    expect(raw, isNot(contains('Protect individual')));
    final loaded = AiChatHistoryEntry.fromSyncJson(jsonDecode(raw));
    final cites = loaded.evidence[1]!.citations;
    expect(cites.map((c) => c.source), [a.book, b.book, a.book, b.book]);
    expect(cites.last.quote(y), 'wary of coercion');
    expect(loaded.generatedTitle, contains(topic.question));
    final legacy = TopicRecord.fromChat(loaded)!;
    expect(legacy.question, topic.question);
    expect(legacy.a.anchors.single.digest, BookCitation.hash(x));
    expect(legacy.b.anchors.single.digest, BookCitation.hash(y));
    expect(legacy.thoughts, isEmpty);
    expect(legacy.a.term, isEmpty);
    expect(legacy.includesChat(legacy), isTrue);
    expect(TopicRecord.fromChat(loaded.copyWith(evidence: const {})), isNull);
    expect(
        TopicRecord.fromChat(loaded.copyWith(evidence: {
          1: BookEvidence(scope: 'whole', citations: [cites[0], cites[0]])
        })),
        isNull);
  });

  test(
      'a missing, invented, swapped or out-of-range citation invalidates the comparison',
      () {
    for (final invalid in [
      {...point}..remove('b'),
      {...point, 'quoteA': point['quoteB']},
      {...point, 'quoteB': 'An invented quotation'},
      {...point, 'quoteA': 'good'},
      {...point, 'text': 'This is correct [5]'},
      {...point, 'a': 0},
      {...point, 'b': 2},
    ]) {
      expect(() => topic.check(reply([point, invalid])), throwsFormatException);
    }
    expect(
        () => topic.check(reply(List.filled(4, point))), throwsFormatException);
    expect(topic.check('{"points":[]}'), isEmpty);
    expect(() => topic.check('Not a response'), throwsFormatException);
  });

  test(
      'snapshots store selected anchors and private notes, never the source text',
      () {
    final record = TopicRecord(
        question: topic.question,
        a: TopicSelection.capture(a, 'good'),
        b: TopicSelection.capture(b, 'liberty'),
        thoughts: 'Look for exceptions');
    final raw = jsonEncode(record.toJson());
    expect(raw, isNot(contains(x.text)));
    expect(raw, isNot(contains(y.text)));
    final round = TopicRecord.fromJson(jsonDecode(raw));
    expect(round.thoughts, record.thoughts);
    expect(round.a.term, 'good');
    expect(round.b.term, 'liberty');
    expect(round.a.book, a.book);
    expect(round.b.anchors, record.b.anchors);
    expect(() => TopicRecord.fromJson({...record.toJson(), 'id': '../old'}),
        throwsFormatException);
    expect(
        () =>
            TopicRecord.fromJson({...record.toJson(), 'b': record.a.toJson()}),
        throwsFormatException);
    expect(
        () => TopicRecord.fromJson({
              ...record.toJson(),
              'a': {
                ...record.a.toJson(),
                'anchors': [
                  {'locator': 'file', 'digest': 'bad'}
                ]
              }
            }),
        throwsFormatException);
  });

  test('empty evidence and copies of the same book cannot form a pair', () {
    expect(() => ThematicReading('why?', a, a), throwsArgumentError);
    expect(
        () => ThematicReading(
            'why?', a, (book: b.book, passages: <BookPassage>[])),
        throwsArgumentError);
    expect(() => ThematicReading(' ', a, b), throwsArgumentError);
    expect(topic.prompt('en'), isNot(contains(a.book.fingerprint)));
    expect(topic.prompt('en'), isNot(contains(x.locator)));
    expect(topic.prompt('zh-CN'), contains('不要强求分歧'));
  });

  test(
      'existing single-book citations stay readable and corrupt identities fail closed',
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
