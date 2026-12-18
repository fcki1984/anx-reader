import 'dart:io';
import 'dart:convert';

import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

BookPassage _passage(String text, [String locator = 'epubcfi(/6/2)']) =>
    BookPassage(text: text, chapter: 'Chapter 1', locator: locator);

void main() {
  const key = '1:abc';
  const model = 'provider/embedding-v1';
  late Directory directory;
  late String path;
  late PassageStore store;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('anx-passage-');
    path = '${directory.path}/book_index.db';
    store = PassageStore(path);
  });
  tearDown(() {
    store.close();
    directory.deleteSync(recursive: true);
  });

  test('event clues never promote a mention across chapters or spine items',
      () {
    for (final (chapter, section) in [('other', 2), ('same', 4), ('same', 2)]) {
      store.replace(key, [
        _passage('林舟在图书馆。'),
        _passage('开学。'),
        const BookPassage(
            text: '林舟外号老林。',
            chapter: '记录',
            chapterId: 'same',
            locator: 'epubcfi(/6/2!/4/6)'),
        BookPassage(
            text: '老林把书捐给了学校。',
            chapter: '记录',
            chapterId: chapter,
            locator: 'epubcfi(/6/$section!/4/8)'),
      ]);
      final result = store.literal(key, '林舟', question: '林舟把书捐给了谁？');
      expect(result.first!.text,
          chapter == 'same' && section == 2 ? '林舟外号老林。' : '林舟在图书馆。');
      expect(result.ids, unorderedEquals(store.literal(key, '林舟').ids));
    }
  });

  test('literal boundary matches require one EPUB text node and chapter', () {
    final left = _passage('长江', 'epubcfi(/6/2!/4/2,/1:0,/1:2)');
    for (final right in [
      _passage('大桥', 'epubcfi(/6/2!/4/4,/1:0,/1:2)'),
      _passage('大桥', 'epubcfi(/6/2!/4/2,/1:3,/1:5)'),
      _passage('大桥', 'epubcfi(/6/4!/4/2,/1:2,/1:4)'),
      const BookPassage(
          text: '大桥',
          chapter: 'Other',
          chapterId: 'new',
          locator: 'epubcfi(/6/2!/4/2,/1:2,/1:4)'),
    ]) {
      store.replace(key, [left, right]);
      expect(store.literal(key, '长江大桥').ids, isEmpty);
    }
    store.replace(key, [left, _passage('大桥', 'epubcfi(/6/2!/4/2,/1:2,/1:4)')]);
    final hit = store.literal(key, '长江大桥').first!;
    expect(hit.locator, 'epubcfi(/6/2!/4/2,/1:0,/1:4)');
    expect(store.byIds(key, [hit.id!]).single.locator, left.locator);
    expect(store.literal(key, '长江').first!.text, left.text);
  });

  test('context excludes overlaps, duplicate neighbors and other PDF pages',
      () {
    store.replace(key, [
      for (var i = 0; i < 4; i++)
        _passage(
            'page 1 fragment $i', 'pdf-sel:v1:p=1&s=${i * 5}&e=${i * 5 + 5}'),
      _passage('other page', 'pdf-sel:v1:p=2&s=0&e=10'),
    ]);
    final hits = store.missingVectors(key, model);
    final context = store.adjacent(key, [hits[1], hits[3], hits[0]], {});
    expect(context.single.passage.id, hits[2].id);
    expect(context.single.before, isFalse);
    expect(context.single.result, 1);
    final joined = store.adjacent(key, [hits[1]], {hits[1].id!});
    expect(joined.map((c) => c.passage.id), [hits[0].id, hits[3].id]);
    expect(joined.map((c) => c.before), [true, false]);
    expect(store.adjacent(key, [hits[4]], {}), isEmpty);
    expect(store.adjacent('other:edition', [hits[1]], {}), isEmpty);
  });

  test('shelf lookup preserves literal phrases, quotes, case and book scope',
      () {
    store.replace(key, [
      _passage('自由意味着选择，He said "Yes!" at 10%_。'),
      _passage('自由与个人选择有关。Éléphant', 'epubcfi(/6/4)'),
    ]);
    store.replace('2:abc', [_passage('自由意味着选择')]);
    expect(store.literal(key, '自由意味着选择').ids, hasLength(1));
    expect(store.literal(key, '自由选择').ids, isEmpty);
    expect(store.literal(key, '自由').ids, hasLength(2));
    expect(store.literal(key, '"yes!"').ids, hasLength(1));
    expect(store.literal(key, '10%_').ids, hasLength(1));
    expect(store.literal(key, 'él').ids, hasLength(1));
    expect(store.literal(key, '  ').first, isNull);
    final ids = store.literal(key, '自由').ids;
    expect(() => store.byIds('2:abc', ids), throwsStateError);
    expect(store.byIds(key, ids).last.locator, 'epubcfi(/6/4)');
    store.replace('1:new', [_passage('自由')]);
    expect(() => store.byIds(key, ids), throwsStateError);
  });

  test('persists, replaces fingerprints and removes only the target book', () {
    store.replace(key, [_passage('星际航行')]);
    store.replace('10:abc', [_passage('星际移民')]);
    store.close();
    store = PassageStore(path);
    expect(store.hasBook(key), isTrue);
    expect(store.search(key, '星际').single.text, '星际航行');
    expect(store.search(key, '星际航行').single.chapter, 'Chapter 1');
    store.replace('1:new', [_passage('极地探险')]);
    expect(store.hasBook(key), isFalse);
    expect(store.search('1:new', '星际航行'), isEmpty);
    expect(store.search('1:new', '极地探险').single.locator, 'epubcfi(/6/2)');
    store.removeBook(1);
    expect(store.hasBook('1:new'), isFalse);
    expect(store.search('10:abc', '星际移民').single.text, '星际移民');
  });

  test('an interrupted replacement leaves the original book searchable', () {
    store.replace(key, [_passage('existing text')]);
    final db = sqlite3.open(path);
    try {
      db.execute('''
        CREATE TRIGGER reject_bad BEFORE INSERT ON passages
        WHEN NEW.body = 'bad' BEGIN SELECT RAISE(ABORT, 'invalid'); END
      ''');
    } finally {
      db.dispose();
    }
    expect(
      () => store.replace('1:new', [_passage('new text'), _passage('bad')]),
      throwsA(isA<SqliteException>()),
    );
    expect(store.hasBook('1:new'), isFalse);
    expect(store.search(key, 'existing').single.text, 'existing text');
  });

  test('supports short Chinese terms, questions, phrases and literal symbols',
      () {
    store.replace(key, [
      _passage('星光下有一座旧车站。'),
      _passage('小明离开故乡，搭上了开往北京的火车。'),
      _passage('He planned to cross the mountain by train.'),
      _passage('A mountain train costs 10% more.'),
      _passage('The letter was signed "OR" by hand.'),
    ]);
    expect(store.search(key, '站').single.text, contains('旧车站'));
    expect(store.search(key, '北京').single.text, contains('火车'));
    expect(store.search(key, '小明为什么离开故乡？').first.text, contains('北京'));
    expect(store.search(key, '小明搭乘火车吗？').first.text, contains('北京'));
    expect(store.search(key, 'mountain TRAIN', limit: 1).single.text,
        contains('10%'));
    expect(store.search(key, 'How did he cross the mountain?').first.text,
        contains('cross'));
    expect(store.search(key, '"OR"').single.text, contains('signed'));
    expect(store.search(key, '%').single.text, contains('10%'));
    expect(store.search(key, 'missingword'), isEmpty);
    expect(store.search(key, '  '), isEmpty);
    expect(store.search(key, 'train', limit: 0), isEmpty);
  });

  test('a database without FTS still supports local search and replacement',
      () {
    store.close();
    final db = sqlite3.open(path);
    try {
      db.execute('DROP TABLE IF EXISTS passage_fts');
    } finally {
      db.dispose();
    }
    store = PassageStore(path);
    store.replace(key, [_passage('HELLO world'), _passage('投影仪启动')]);
    expect(store.search(key, 'hello world').single.text, 'HELLO world');
    expect(store.search(key, '投影仪').single.text, '投影仪启动');
    store.replace(key, [_passage('other')]);
    expect(store.search(key, '投影仪'), isEmpty);
  });

  test('finds the selected occurrence within an EPUB spine in reading order',
      () {
    store.replace(key, [
      _passage('相同的词在第一章', 'epubcfi(/6/2[one]!/4/2/1:0)'),
      _passage('相同的词在第二章开头', 'epubcfi(/6/4[two]!/4/2,/1:0,/1:25)'),
      _passage('上文', 'epubcfi(/6/4[two]!/4/4/1:0)'),
      _passage('相同的词第二次出现', 'epubcfi(/6/4[two]!/4/10,/1:0,/1:30)'),
      _passage('下文', 'epubcfi(/6/4[two]!/4/12/1:0)'),
    ]);
    final part = store.chapter(key, 'epubcfi(/6/4[two])');
    expect(part.map((p) => p.text), ['相同的词在第二章开头', '上文', '相同的词第二次出现', '下文']);
    final nearby =
        store.nearby(key, '相同的词', locator: 'epubcfi(/6/4!/4/10,/1:2,/1:6)');
    expect(nearby.map((p) => p.text), ['上文', '相同的词第二次出现', '下文']);
    expect(store.nearby(key, 'missing'), isEmpty);
  });

  test('uses the PDF page and text offset including cross-chunk selections',
      () {
    store.replace(key, [
      _passage('echo on page one', 'pdf-sel:v1:p=1&s=0&e=100'),
      _passage('echo near top, end after', 'pdf-sel:v1:p=2&s=0&e=100'),
      _passage('before', 'pdf-sel:v1:p=2&s=100&e=200'),
      _passage('echo near end', 'pdf-sel:v1:p=2&s=200&e=300'),
      _passage('after', 'pdf-sel:v1:p=2&s=300&e=400'),
    ]);
    expect(store.chapter(key, 'epubcfi(/6/4)'), hasLength(4));
    expect(store.chapter(key, 'pdf-sel:v1:p=2&s=350&e=360'), hasLength(4));
    expect(store.chapter(key, 'epubcfi(/6/200)'), isEmpty);
    for (final selected in ['echo', 'end after']) {
      final hits =
          store.nearby(key, selected, locator: 'pdf-sel:v1:p=2&s=210&e=304');
      expect(hits.map((p) => p.text), ['before', 'echo near end', 'after']);
    }
  });

  test('caches vectors by model and fuses lexical and cosine ranks', () {
    store.replace(key, [
      _passage('train station'),
      _passage('railway platform'),
      _passage('train trip')
    ]);
    final batch = store.missingVectors(key, model);
    expect(store.missingVectors(key, model, limit: 1), hasLength(1));
    store.saveVectors(key, model, batch, [
      [0, 9],
      [1, 0],
      [30, 40]
    ]);
    store.close();
    store = PassageStore(path);
    expect(store.missingVectors(key, model), isEmpty);
    expect(store.missingVectors(key, 'other'), hasLength(3));
    expect(store.search(key, 'train'), hasLength(2));
    final hybrid = store.search(key, 'train', vector: [1, 0], model: model);
    expect(hybrid.first.text, 'train trip');
    expect(hybrid.map((p) => p.text), contains('railway platform'));
    final semantic = store.search(key, 'travel', vector: [5, 0], model: model);
    expect(semantic.map((p) => p.text), ['railway platform', 'train trip']);
    expect(
        store.search(key, 'travel', vector: [1, 0], model: 'other'), isEmpty);
    expect(
        store.search(key, 'travel', vector: [1, 0, 0], model: model), isEmpty);
    expect(
        store.search(key, 'train', vector: [0, 0], model: model), hasLength(2));
  });

  test(
      'chat restores a definition between mentions only in the same chapter and section',
      () {
    for (final (chapter, section) in [('a', 2), ('b', 2), ('a', 4)]) {
      store.replace(key, [
        const BookPassage(
            text: 'storm reported',
            chapter: 'Log',
            chapterId: 'a',
            locator: 'epubcfi(/6/2!/4/2)'),
        BookPassage(
            text: 'The wind exceeded 60 mph.',
            chapter: 'Log',
            chapterId: chapter,
            locator: 'epubcfi(/6/$section!/4/4)'),
        const BookPassage(
            text: 'storm ended',
            chapter: 'Log',
            chapterId: 'a',
            locator: 'epubcfi(/6/2!/4/6)'),
        const BookPassage(
            text: 'Radar report',
            chapter: 'Other',
            chapterId: 'c',
            locator: 'epubcfi(/6/6!/4/8)'),
      ]);
      store.saveVectors(key, model, store.missingVectors(key, model), [
        [1, .10],
        [1, .04],
        [1, .12],
        [1, 0],
      ]);
      final result = store.search(key, 'storm threshold',
          model: model, vector: [1, 0], preferSemantic: true, limit: 3);
      expect(result.map((p) => p.text), [
        'Radar report',
        'storm reported',
        if (chapter == 'a' && section == 2)
          'The wind exceeded 60 mph.'
        else
          'storm ended'
      ]);
      expect(store.literal(key, 'storm').ids, hasLength(2));
    }
  });

  test('chat uses lexical evidence to break close semantic ties only', () {
    store.replace(key, [
      _passage('The ferry returned at dawn.'),
      _passage('The boat crossed the river.'),
      _passage('A launch arrived at the pier.'),
      _passage('The ferry to UK ports.'),
    ]);
    store.saveVectors(key, model, store.missingVectors(key, model), [
      [1, 0.12], // Close enough for the single word "ferry" to help.
      [1, 0], // Closest match, even with no shared words.
      [1, 0.10],
      [1, 0.25], // Both "ferry" and "UK", but noticeably less similar.
    ]);
    final hits = store.search(key, 'UK ferry',
        model: model, vector: [1, 0], preferSemantic: true);
    expect(hits.map((p) => p.text), [
      'The boat crossed the river.',
      'The ferry returned at dawn.',
      'A launch arrived at the pier.',
      'The ferry to UK ports.',
    ]);
    final crossLanguage = store.search(key, '渡船什么时候抵达？',
        model: model, vector: [1, 0], preferSemantic: true);
    expect(crossLanguage.map((p) => p.id),
        store.semantic(key, model, [1, 0], 4).map((p) => p.id));
  });

  test('ignores stale embeddings and rolls back a malformed batch', () {
    store.replace(key, [_passage('one'), _passage('two')]);
    final original = store.missingVectors(key, model);
    expect(
        () => store.saveVectors(key, model, original, [
              [1.0],
              [double.nan]
            ]),
        throwsArgumentError);
    expect(store.missingVectors(key, model), hasLength(2));
    store.replace(key, [_passage('new')]);
    store.saveVectors(key, model, original, [
      [1.0],
      [1.0]
    ]);
    expect(store.missingVectors(key, model).single.text, 'new');
  });

  test(
      'scopes search to chapter and completed reading passages, resolves by digest',
      () {
    final old = _passage('needle earlier', 'epubcfi(/6/2!/4/2/1:0)');
    final crossing =
        _passage('needle crossing', 'epubcfi(/6/2!/4/4,/1:0,/1:20)');
    final current = _passage('needle current', 'epubcfi(/6/2!/4/6/1:0)');
    final otherChapter = BookPassage(
        text: 'needle other',
        chapter: 'Two',
        chapterId: 'epubcfi(/6/2!/4/10)',
        locator: 'epubcfi(/6/2!/4/10/1:0)');
    store.replace(key, [old, crossing, current, otherChapter]);
    expect(
        store
            .search(key, 'needle',
                scope: PassageScope.read,
                locator: 'epubcfi(/6/2!/4/4,/1:8,/1:9)')
            .map((p) => p.text),
        ['needle earlier']);
    expect(
        store.search(key, 'needle', scope: PassageScope.read, locator: 'bad'),
        isEmpty);
    expect(
        store
            .search(key, 'needle',
                scope: PassageScope.chapter, locator: current.locator)
            .map((p) => p.text),
        containsAll(['needle earlier', 'needle crossing', 'needle current']));
    final digest = sha256.convert(utf8.encode(crossing.text)).toString();
    expect(store.resolve(key, crossing.locator, digest)?.text, crossing.text);
    expect(store.resolve(key, crossing.locator, 'wrong'), isNull);
    expect(
        store.resolve(key, crossing.locator, digest,
            scope: PassageScope.read, boundary: 'epubcfi(/6/2!/4/4,/1:8,/1:9)'),
        isNull);
    expect(
        store
            .resolve(key, crossing.locator, digest,
                scope: PassageScope.read, boundary: 'epubcfi(/6/2!/4/6/1:0)')
            ?.text,
        crossing.text);
  });

  test('recent returns only passages before the current PDF page', () {
    store.replace(key, [
      _passage('prior one', 'pdf-sel:v1:p=1&s=0&e=10'),
      _passage('prior two', 'pdf-sel:v1:p=2&s=0&e=10'),
      _passage('current', 'pdf-sel:v1:p=3&s=0&e=10'),
      _passage('future', 'pdf-sel:v1:p=4&s=0&e=10'),
    ]);
    expect(store.recent(key, 'pdf-sel:v1:p=3&s=1&e=2').map((p) => p.text),
        ['prior two', 'prior one']);
    expect(store.recent(key, 'unrecognized'), isEmpty);
  });
}
