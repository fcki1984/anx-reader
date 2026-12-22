import 'dart:io';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/tools/book_content_search_tool.dart';
import 'package:anx_reader/service/ai/tools/repository/book_content_search_repository.dart';
import 'package:anx_reader/service/ai/tools/repository/books_repository.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/local_encoder.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/reader_search.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../fixtures/embedding_bench/sample_book.dart';

class _LocalBooks extends BooksRepository {
  _LocalBooks(this.book);
  final Book book;
  @override
  Future<Map<int, Book>> fetchByIds(Iterable<int> ids) async => {book.id: book};
}

class _NoPlayer extends Fake implements WidgetRef {}

void main() {
  late Book book;
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('anx-reader-local-');
    final old = documentPath;
    documentPath = dir.path;
    testCacheDirOverride = dir;
    addTearDown(() async {
      documentPath = old;
      testCacheDirOverride = null;
      await dir.delete(recursive: true);
    });
    book = Book.mock()..filePath = 'sample.epub';
    writeEpub(
        book.fileFullPath,
        '<h1>第一章　旧渡口</h1><p>林舟把船拴在最后一根木桩上。他说，等北岸的槐花开了，就回来教阿澄划船。</p>'
        '<h1>第二章　夜航</h1><p>林舟推开舱门时，雾已经漫上了甲板。阿澄站在岸边，直到那盏灯消失在河心，才想起信还在自己手里。</p>'
        '<h1>第三章　来客</h1><p>从县城来的是个教书先生，行李里只有一把雨伞和两本旧字典。</p>'
        '<h1>第四章　邮局</h1><p>镇上的邮局每逢星期三休息。春天的信，直到入夏才到北岸。</p>'
        '<h1>第五章　潮水</h1><p>潮水退后，阿澄在石滩上拾到了一只木头做的小鸟。</p>'
        '<h1>第六章　相逢</h1><p>人们传说林舟那晚就淹死了。可到了秋天，阿澄在北岸的药铺见到了他。</p>'
        '<h1>第七章　纸船</h1><p>小孩们把纸船放进水里，猜哪一只先过桥洞。</p>'
        '<h1>第八章　初雪</h1><p>入冬后的第三天，林舟病逝在北岸。阿澄把那封没能送出的信，搁在了他的旧船上。</p>');
  });
  test(
      'semantic status distinguishes missing inputs, model and edition changes without building',
      () async {
    const model = LocalModel.bge;
    final index = BookIndex.instance;
    Future<SemanticStatus> status([LocalModel? selected = model]) async =>
        (await ReaderMatches.semanticIndex(book, model: () async => selected))
            .status;
    expect(await status(), SemanticStatus.incomplete);
    expect(await index.inventory(bookId: book.id), isEmpty);
    final key = await index.ensure(book);
    final batch = await index.pending(key, model.key);
    await index.cacheVectors(key, model.key, [
      batch.first
    ], [
      [1, 0]
    ]);
    expect(await status(), SemanticStatus.incomplete);
    expect(await status(LocalModel.e5), SemanticStatus.modelChanged);
    final remaining = await index.pending(key, model.key, limit: 100);
    await index.cacheVectors(key, model.key, remaining, [
      for (final _ in remaining) [1, 0]
    ]);
    expect(await status(), SemanticStatus.ready);
    writeEpub(book.fileFullPath, '<p>New edition</p>');
    expect(await status(), SemanticStatus.editionChanged);
    expect((await index.stats(key, model.key)).done, 1 + remaining.length);
    File(book.fileFullPath).deleteSync();
    expect(await status(), SemanticStatus.missingFile);
  });

  test(
      'EPUB keywords can bridge a split in one text node and restore its source',
      () async {
    final body = '${'水' * 598}长江大桥旁边是学校。';
    writeEpub(book.fileFullPath, '<p>$body</p><p>$body</p>');
    final index = BookIndex.instance;
    final key = await index.ensure(book);
    final before = await index.stats(key, 'unused');
    final matches = await ReaderMatches.find(
        book, '长江大桥', ReaderSearchMode.keyword,
        limit: 1);
    expect(matches.passages.single.text, contains('长江大桥'));
    expect(matches.hasMore, isTrue);
    await matches.more();
    expect(matches.passages, hasLength(2));
    expect(matches.passages.last.text, contains('长江大桥'));
    final sources = ChatBookSources(book.id);
    final tool = BookContentSearchTool(BookContentSearchRepository(
        ref: _NoPlayer(),
        booksRepository: _LocalBooks(book),
        sources: sources));
    await tool.run(tool.parseInput(
        {'bookId': book.id, 'keyword': '长江大桥', 'maxCharacters': 100}));
    final citations = sources.evidence!.citations;
    expect(citations, hasLength(2));
    for (final citation in citations) {
      final hit = await index.resolve(book, citation.locator, citation.digest);
      expect(citation.quote(hit!), contains('长江大桥'));
      expect(await index.resolve(book, citation.locator, 'wrong'), isNull);
    }
    expect(await index.stats(key, 'unused'), before);
    expect((await index.literal(key, '长江大桥')).first!.text, contains('长江大桥'));
  });

  test('chat returns a joined quote once even when both halves rank highly',
      () async {
    writeEpub(
        book.fileFullPath, '<p>${'水' * 598}长江大桥${'岸' * 598}</p><p>渡轮已停运。</p>');
    final index = BookIndex.instance;
    final key = await index.ensure(book);
    const model = LocalModel.bge;
    final batch = await index.pending(key, model.key);
    expect(batch, hasLength(3));
    await index.cacheVectors(key, model.key, batch, [
      [1, 0],
      [1, 0.1],
      [1, 0.2]
    ]);
    final result = await ReaderMatches.forChat(book, '长江大桥',
        limit: 3, model: () async => model, encode: (m, q) async => [1, 0]);
    expect(result.mode, 'hybrid');
    expect(result.matches.passages, hasLength(2));
    expect(result.matches.passages.first.text, contains('长江大桥'));
    expect(result.matches.passages.last.text, contains('渡轮'));
    expect(await result.matches.context(), isEmpty);
  });

  test(
      'optional context connects identities and events with separate citations',
      () async {
    final rows = writeAdjacentBook(book.fileFullPath);
    for (final (i, row) in rows.indexed) {
      final sources = ChatBookSources(book.id);
      final tool = BookContentSearchTool(BookContentSearchRepository(
          ref: _NoPlayer(),
          booksRepository: _LocalBooks(book),
          sources: sources));
      final input = {'keyword': row[0], 'mode': 'keyword'};
      final first = await tool.run(tool.parseInput(input));
      expect(first.containsKey('context'), isFalse);
      final followUp = await tool.run(tool
          .parseInput({...input, 'book_id': book.id, 'includeContext': true}));
      expect(followUp['results'], first['results']);
      final extra = (followUp['context'] as List).single;
      expect(extra['position'], i.isEven ? 'after' : 'before');
      expect(extra['source'], 2);
      expect(extra['adjacentToSource'], 1);
      expect(followUp.toString(), isNot(contains('epubcfi(')));
      expect(followUp.toString(), isNot(contains(row[4])));
      expect(sources.evidence!.citations, hasLength(2));
      for (final c in sources.evidence!.citations) {
        final passage =
            await BookIndex.instance.resolve(book, c.locator, c.digest);
        expect(c.quote(passage!), contains(row[c.number + 1]));
      }
    }
  });

  test('context relates to the citation, even when result order restarts',
      () async {
    final rows = writeAdjacentBook(book.fileFullPath);
    final sources = ChatBookSources(book.id);
    BookContentSearchTool search(ChatBookSources? session) =>
        BookContentSearchTool(BookContentSearchRepository(
            ref: _NoPlayer(),
            booksRepository: _LocalBooks(book),
            sources: session));
    final tool = search(sources);
    Map<String, dynamic> args(String query) => {
          'keyword': query,
          'mode': 'keyword',
          'bookId': book.id,
          'includeContext': true
        };
    await tool.run(tool.parseInput(args(rows[0][0])));
    final next = await tool.run(tool.parseInput(args(rows[1][0])));
    final extra = (next['context'] as List).single;
    expect(extra['resultNumber'], 1);
    expect(extra['adjacentToSource'], 3);
    expect(extra['source'], 4);
    expect(next['hint'], contains('[3][4]'));
    final unnumbered = search(null);
    final legacy =
        await unnumbered.run(unnumbered.parseInput(args(rows[1][0])));
    expect(legacy.toString(), contains('epubcfi('));
    expect(legacy.toString(), isNot(contains('adjacentToSource')));
    final missing = await tool.run(tool.parseInput(args('从未出现的整句')));
    expect(missing['results'], isEmpty);
    expect(missing['hint'], isNotEmpty);
    expect(sources.evidence!.citations, hasLength(4));
  });

  test('near-name checks use the returned sources, not assumed positions',
      () async {
    final rows = writeAdjacentBook(book.fileFullPath);
    final sources = ChatBookSources(book.id);
    final tool = BookContentSearchTool(BookContentSearchRepository(
        ref: _NoPlayer(),
        booksRepository: _LocalBooks(book),
        sources: sources));
    await tool
        .run(tool.parseInput({'keyword': rows.first.first, 'mode': 'keyword'}));
    final result = await tool.run(tool.parseInput({'keyword': rows[8][1]}));
    final check = result['nameCheck'] as Map;
    expect(check['spelling'], rows[8][0]);
    expect(check['sameChapterNeighborSource'], 2);
    expect(check['exactNameSource'], 3);
    final evidence = sources.evidence!.citations;
    for (final (source, text) in [(2, rows[8][3]), (3, rows[8][2])]) {
      final c = evidence.singleWhere((c) => c.number == source);
      final passage =
          await BookIndex.instance.resolve(book, c.locator, c.digest);
      expect(c.quote(passage!), contains(text));
    }
  });

  test('repeat mentions use the question only in contextual chat lookup',
      () async {
    final rows =
        writeAdjacentBook(book.fileFullPath, fixture: 'adjacent_repeat');
    for (final (i, row) in rows.indexed.skip(6)) {
      final sources = ChatBookSources(book.id);
      final tool = BookContentSearchTool(BookContentSearchRepository(
          ref: _NoPlayer(),
          booksRepository: _LocalBooks(book),
          readerQuery: row[1],
          sources: sources));
      final input = {'keyword': row[0], 'mode': 'keyword', 'maxResults': 1};
      final plain = await tool.run(tool.parseInput(input));
      expect(plain['results'].toString(), contains(rows.first[2]));
      final data =
          await tool.run(tool.parseInput({...input, 'includeContext': true}));
      expect(data['results'].toString(), contains(row[2]), reason: row[1]);
      expect(data['context'].toString(), contains(row[3]));
      expect(data.toString(), isNot(contains(row[4])));
      expect(data['completed'], false);
      final grouped = await tool.run(tool.parseInput({
        'keyword': row[0],
        'mode': 'keyword',
        'includeContext': true,
      }));
      final first = (grouped['results'] as List).first;
      final neighbor = first[i.isEven ? 'after' : 'before'];
      expect(neighbor['source'], (data['context'] as List).single['source']);
      expect(neighbor['matches'].single['match'], contains(row[3]));
      expect(grouped['context'], isNull);
      expect(grouped['hint'],
          contains('[${first['source']}][${neighbor['source']}]'));

      final found = await ReaderMatches.find(
          book, row[0], ReaderSearchMode.keyword,
          limit: 1, question: row[1]);
      expect(found.passages.single.id, inInclusiveRange(i * 3 + 1, i * 3 + 2));
      await found.more();
      expect(found.passages.map((p) => p.id).toSet(), hasLength(rows.length));
      expect(found.hasMore, isFalse);
    }
    final plain =
        await ReaderMatches.find(book, rows.first[0], ReaderSearchMode.keyword);
    expect(plain.passages.first.text, contains(rows.first[2]));
    final unrelated = await ReaderMatches.find(
        book, rows.first[0], ReaderSearchMode.keyword,
        question: '他为什么取消婚礼？');
    expect(
        unrelated.passages.map((p) => p.id), plain.passages.map((p) => p.id));
  });

  test('context keeps the closest text and complete Unicode characters',
      () async {
    final prior = '甲' * 99;
    final next = '乙' * 96;
    writeEpub(
        book.fileFullPath,
        '<h1 id="a">记录</h1><p>开头𠀀$prior</p><h2>中间</h2><p>林舟</p>'
        '<h2>附录</h2><p>$next𠀀结尾</p>',
        toc: '<a href="part.xhtml#a">记录</a>');
    final sources = ChatBookSources(book.id);
    final tool = BookContentSearchTool(BookContentSearchRepository(
        ref: _NoPlayer(),
        booksRepository: _LocalBooks(book),
        sources: sources));
    final result = await tool.run(tool.parseInput({
      'keyword': '林舟',
      'mode': 'keyword',
      'includeContext': true,
      'maxCharacters': 100
    }));
    expect((result['context'] as List).map((e) => e['matches'][0]['match']),
        [prior, '附录\n$next']);
    for (final c in sources.evidence!.citations.skip(1)) {
      final passage =
          await BookIndex.instance.resolve(book, c.locator, c.digest);
      expect(c.quote(passage!), c.number == 2 ? prior : '附录\n$next');
    }
  });

  test(
      'cross-book results keep the edition, even for identical extracts and titles',
      () async {
    final other = Book.mock()
      ..id = book.id + 1
      ..title = '同名书'
      ..filePath = 'other.epub';
    book.title = other.title;
    const shared = '<h1>开头</h1><p>订阅费由各村分担。</p>';
    writeEpub(book.fileFullPath, '$shared<h1>明细</h1><p>甲本。</p>');
    writeEpub(other.fileFullPath, '$shared<h1>明细</h1><p>乙本。</p>');
    final index = BookIndex.instance;
    for (final attached in [book.id, null]) {
      final sources = ChatBookSources(attached);
      Future<int> lookup(Book target) async {
        final tool = BookContentSearchTool(BookContentSearchRepository(
            ref: _NoPlayer(),
            booksRepository: _LocalBooks(target),
            sources: sources));
        final result = await tool.run(tool.parseInput(
            {'bookId': target.id, 'keyword': '各村分担', 'mode': 'keyword'}));
        return (result['results'] as List).single['source'] as int;
      }

      expect(await lookup(book), 1);
      expect(await lookup(other), 2);
      expect(await lookup(other), 2);
      final saved = BookEvidence.fromJson(sources.evidence!.toJson());
      final first = saved.citations.first, second = saved.citations.last;
      expect(first.digest, second.digest);
      expect(first.locator, second.locator);
      expect(
          first.source, attached == null ? await noteSourceBook(book) : null);
      expect(second.source, await noteSourceBook(other));
      expect(second.source, isNot(first.source));
      expect(saved.toJson().toString(), isNot(contains('订阅费')));
      final p = await index.resolve(other, second.locator, second.digest);
      expect(second.quote(p!), contains('各村分担'));
      expect(
          sources.add(other.id, p, 0, 1,
              indexKey: await index.fileKey(book), title: other.title),
          isNull);
      final restricted = BookContentSearchTool(
          BookContentSearchRepository(
              ref: _NoPlayer(),
              booksRepository: _LocalBooks(other),
              sources: sources),
          onlyBookId: book.id);
      await expectLater(
          restricted.run(
              restricted.parseInput({'bookId': other.id, 'keyword': '各村分担'})),
          throwsArgumentError);
    }
  });

  test('body search requires a known unambiguous book, including follow-ups',
      () {
    final tool = BookContentSearchTool(BookContentSearchRepository(
        ref: _NoPlayer(), booksRepository: _LocalBooks(book)));
    for (final json in [
      <String, dynamic>{},
      {'book_id': 2, 'bookId': 3},
      {'book_id': 1.5},
      {'bookId': -1},
    ]) {
      expect(() => tool.parseInput({...json, 'keyword': '林舟'}),
          throwsFormatException);
    }
  });

  test('EPUB joins preserve word spacing and never bridge different paragraphs',
      () async {
    writeEpub(book.fileFullPath,
        '<p>${'a' * 586} New York City continues to grow as time passes.</p>');
    final matches = await ReaderMatches.find(
        book, 'York City continues', ReaderSearchMode.keyword);
    expect(matches.passages.single.text, contains('York City continues'));
    expect(
        (await ReaderMatches.find(
                book, 'York Citycontinues', ReaderSearchMode.keyword))
            .passages,
        isEmpty);
  });

  test(
      'reader search pages literal hits and never expands a phrase into tokens',
      () async {
    final exact = await ReaderMatches.find(book, '林舟', ReaderSearchMode.keyword,
        limit: 2);
    expect(exact.hasMore, isTrue);
    await exact.more();
    expect(exact.passages.length, 4);
    expect(exact.hasMore, isFalse);
    expect(
        (await ReaderMatches.find(book, '最后会死吗', ReaderSearchMode.keyword))
            .passages,
        isEmpty);
    await expectLater(
        ReaderMatches.find(book, '谁去世了', ReaderSearchMode.semantic,
            model: () async => null),
        throwsA(isA<SemanticUnavailable>()));
  });

  test(
      'tool accepts legacy keywords and returns stable source numbers for one turn',
      () async {
    final sources = ChatBookSources(book.id);
    final tool = BookContentSearchTool(BookContentSearchRepository(
        ref: _NoPlayer(),
        booksRepository: _LocalBooks(book),
        sources: sources));
    final name = tool.parseInput({'bookId': book.id, 'keyword': '林舟'});
    final hits = (await tool.run(name))['results'] as List;
    expect(hits.map((e) => e['source']), [1, 2, 3, 4]);
    final again = (await tool.run(
            tool.parseInput({'bookId': book.id, 'keyword': '病逝'})))['results']
        as List;
    expect(again.single['source'], 4);
    final saved = BookEvidence.fromJson(sources.evidence!.toJson());
    final original = saved.citations.last;
    expect(saved.toJson().toString(), isNot(contains('病逝在北岸')));
    final p = await BookIndex.instance
        .resolve(book, original.locator, original.digest);
    expect(original.quote(p!), contains('病逝在北岸'));
    expect(sources.add(book.id + 1, p, 0, 1), isNull);
    expect(sources.add(book.id, p, -1, 1), isNull);
    expect(ChatBookSources(book.id).evidence, isNull);
  });

  test(
      'semantic ranking keeps cosine order and does not mix in keyword matches',
      () async {
    final index = BookIndex.instance;
    final key = await index.ensure(book);
    const model = LocalModel.e5;
    final batch = await index.pending(key, model.key);
    await index.cacheVectors(key, model.key, batch, [
      [0, 1],
      [1, 1],
      [2, 1],
      [1, 0]
    ]);
    expect(await ReaderMatches.semanticReady(book, model: () async => model),
        isFalse);
    await expectLater(
        ReaderMatches.find(book, '最后', ReaderSearchMode.semantic,
            model: () async => model, encode: (m, q) async => [1, 0]),
        throwsA(isA<SemanticUnavailable>()));
    final rest = await index.pending(key, model.key);
    await index.cacheVectors(key, model.key, rest, [
      for (final _ in rest) [0, 1]
    ]);
    expect(await ReaderMatches.semanticReady(book, model: () async => model),
        isTrue);
    expect(await ReaderMatches.semanticReady(book, model: () async => null),
        isFalse);
    final auto = await ReaderMatches.forChat(book, '林舟',
        limit: 3, model: () async => model, encode: (m, q) async => [1, 0]);
    expect(auto.mode, 'hybrid');
    expect(auto.matches.passages.first.text, contains('林舟'));
    expect(auto.matches.passages.map((p) => p.locator).toSet(), hasLength(3));
    final broken = await ReaderMatches.forChat(book, '病逝',
        limit: 3,
        model: () async => model,
        encode: (m, q) async => throw StateError('unavailable'));
    expect(broken.mode, 'keyword');
    expect(broken.matches.passages.single.text, contains('病逝'));
    final hits = await ReaderMatches.find(book, '最后', ReaderSearchMode.semantic,
        limit: 2, model: () async => model, encode: (m, q) async => [1, 0]);
    expect(hits.passages.map((p) => p.id), [batch[3].id, batch[2].id]);
  });

  test('same-chapter references must not override direct or ambiguous evidence',
      () async {
    const model = LocalModel.bge;
    Future<List<String>> search(List<String> lines,
        {bool split = false, String question = '沈乔为什么退票？'}) async {
      final chapter = StringBuffer(), toc = StringBuffer();
      for (final (i, text) in lines.indexed) {
        chapter.write('<h1 id="h$i">记录</h1><p>$text</p>');
        if (split || i <= 1) toc.write('<a href="part.xhtml#h$i">记录</a>');
      }
      writeEpub(book.fileFullPath, chapter.toString(), toc: toc.toString());
      final index = BookIndex.instance;
      final key = await index.rebuild(book);
      final batch = await index.pending(key, model.key, limit: 10);
      expect(batch, hasLength(lines.length));
      // Reproduce a high-scoring competing name without a model download.
      await index.cacheVectors(key, model.key, batch, [
        for (var i = 0; i < lines.length; i++) [1, i.toDouble()],
      ]);
      final result = await ReaderMatches.forChat(book, question,
          limit: 5, model: () async => model, encode: (m, q) async => [1, 0]);
      expect(result.mode, 'hybrid');
      final link = result.matches.nameMatch;
      if (link != null) {
        expect(result.matches.passages[1].text, contains(link));
        expect(result.matches.passages[0].chapterId,
            result.matches.passages[1].chapterId);
      }
      return result.matches.passages
          .map((p) => p.text.split('\n').last)
          .toList();
    }

    const other = '沈桥退票是因为买错了日期。';
    const intro = '沈乔是列车上的售票员。';
    const event = '售票员发现票价多算了，立即把钱退了。';
    const pronoun = '她没有退钱，窗口早已关闭。';
    expect(await search([other, intro, event]), [event, intro, other]);
    expect(await search([other, pronoun, intro]), [pronoun, intro, other]);
    expect(await search([other, intro, event], question: '最后沈乔为什么退票？'),
        [event, intro, other]);
    const conflict = 'Shane refused to leave the cabin.';
    const intro2 = 'Sane was the new captain.';
    const event2 = 'The captain had to stay on duty.';
    expect(
        await search([conflict, intro2, event2],
            question: 'Why did Sane stay?'),
        [event2, intro2, conflict]);
    expect(
        (await search(['Saner left town.', intro2, event2],
                question: 'Why did Sane stay?'))
            .first,
        'Saner left town.');
    expect((await search([other, intro, event], split: true)).first, other);
    const rival = 'Nora left for the coast this morning.';
    const clerk = 'Noel was the clerk at the entrance.';
    const signed = 'The clerk signed the register at noon.';
    const who = 'Why did Noel leave?';
    expect(await search([rival, clerk, signed], question: who),
        [signed, clerk, rival]);
    expect(
        (await search([rival, 'Noelle was the clerk.', signed], question: who))
            .first,
        rival);
    const opening = '有时候，不需要证明。';
    expect(
        (await search([opening, '很少有人觉得需要证明。', '他用一个比喻讲清了理由。'],
                question: '为什么有人觉得不需要证明的道理像变魔术？'))
            .first,
        opening);
    for (final lines in [
      [other, intro, '大风刮倒了站牌。'],
      [other, intro, '沈乔把行李放在窗口。', event],
      [other, '沈乔退票是因为生病。', pronoun],
      [other, pronoun, intro, event],
      ['旅客买错车票，打算退票。', intro, event],
      [intro, pronoun, other],
    ]) {
      expect((await search(lines)).first, lines.first);
    }
  });

  final root = Platform.environment['ANX_TEST_MODELS'];
  test(
      'same first and follow-up queries compare text ranking with real hybrid search',
      () async {
    final rows =
        writeAdjacentBook(book.fileFullPath, fixture: 'adjacent_followup');
    final original = (book.lastReadPosition, book.readingPercentage);
    final installer = ModelInstall(supportDirectory: () async => dir);
    for (final model in LocalModel.values) {
      final path = '$root/${model.name}';
      await installer.importFiles(
          model, [File('$path/model.onnx'), File('$path/tokenizer.json')]);
      final job = LocalIndex(installer: installer);
      addTearDown(job.dispose);
      expect(await job.start(book, model), isTrue);
      final worker = LocalEncoder(model, await installer.directory(model));
      try {
        for (final hybrid in [false, true]) {
          final paired = [0, 0], includingContext = [0, 0], wrongFirst = [0, 0];
          for (final row in rows) {
            for (final turn in [0, 1]) {
              // The second query names the same person but asks about the event.
              final result = await ReaderMatches.forChat(book, row[turn],
                  limit: 5,
                  model: () async => hybrid ? model : null,
                  encode: (m, q) async =>
                      (await worker.encode([q], query: true)).single);
              expect(
                  result.mode,
                  hybrid
                      ? 'hybrid'
                      : turn == 0
                          ? 'keyword'
                          : 'lexical');
              final matches = result.matches;
              expect(matches.key, await BookIndex.instance.fileKey(book));
              final snippets = matches.passages.map((p) => p.text).toList();
              bool foundBoth() =>
                  snippets.any((s) => s.contains(row[2])) &&
                  snippets.any((s) => s.contains(row[3]));
              if (turn == 0) expect(snippets.first, contains(row[0]));
              if (snippets.isNotEmpty && snippets.first.contains(row[4]))
                wrongFirst[turn]++;
              if (foundBoth()) paired[turn]++;
              snippets
                  .addAll((await matches.context()).map((c) => c.passage.text));
              if (foundBoth()) includingContext[turn]++;
              for (final p in matches.passages) {
                final resolved = await BookIndex.instance
                    .resolve(book, p.locator, BookCitation.hash(p));
                expect(resolved?.text, p.text);
              }
            }
          }
          expect(includingContext.first, rows.length);
          if (hybrid) expect(paired.last, greaterThanOrEqualTo(9));
          stdout.writeln(
              '${model.name} hybrid=$hybrid n=${rows.length} first/followup top5=$paired withContext=$includingContext distractorFirst=$wrongFirst');
        }
      } finally {
        worker.close();
        await worker.stopped;
      }
    }
    expect((book.lastReadPosition, book.readingPercentage), original);
  },
      timeout: const Timeout(Duration(minutes: 3)),
      skip: root == null ? 'Set ANX_TEST_MODELS' : false);

  for (final (fixture, minimum, maxWrong, topFive) in [
    ('adjacent', 11, 0, 11),
    ('adjacent_unseen', 12, 0, 12),
    ('adjacent_confirmation', 9, 1, 10),
    ('adjacent_blind', 8, 1, 10),
    ('adjacent_audit', 8, 1, 10),
    ('adjacent_followup', 9, 1, 9),
  ]) {
    test(
        'automatic search links identity and event with both models ($fixture)',
        () async {
      final rows = writeAdjacentBook(book.fileFullPath, fixture: fixture);
      final installer = ModelInstall(supportDirectory: () async => dir);
      for (final model in LocalModel.values) {
        final path = '$root/${model.name}';
        await installer.importFiles(
            model, [File('$path/model.onnx'), File('$path/tokenizer.json')]);
        final job = LocalIndex(installer: installer);
        addTearDown(job.dispose);
        expect(await job.start(book, model), isTrue);
        expect(job.done, rows.length * 3);
        final encoder = LocalEncoder(model, await installer.directory(model));
        addTearDown(encoder.close);
        for (final field in [0, 1]) {
          int primary = 0, expanded = 0, paired = 0, wrong = 0;
          for (final row in rows) {
            final result = await ReaderMatches.forChat(book, row[field],
                limit: 5,
                model: () async => model,
                encode: (m, q) async =>
                    (await encoder.encode([q], query: true)).single);
            expect(result.mode, 'hybrid');
            final snippets =
                result.matches.passages.map((p) => p.text).toList();
            bool complete() =>
                snippets.any((s) => s.contains(row[2])) &&
                snippets.any((s) => s.contains(row[3]));
            if (snippets.first.contains(row[3]) &&
                snippets[1].contains(row[2])) {
              paired++;
            }
            if (snippets.first.contains(row[4])) wrong++;
            if (complete()) primary++;
            final context = await result.matches.context();
            snippets.addAll(context.map((c) => c.passage.text));
            if (complete()) expanded++;
          }
          stdout.writeln(
              '${model.name} ${field == 0 ? "name" : "question"} $primary -> $expanded, pairs first $paired, near-name first $wrong');
          if (field == 0) {
            expect(expanded, rows.length);
          } else {
            expect(primary, greaterThanOrEqualTo(topFive));
            expect(expanded, greaterThanOrEqualTo(primary));
            expect(paired, greaterThanOrEqualTo(minimum));
            expect(wrong, lessThanOrEqualTo(maxWrong));
          }
        }
      }
    },
        timeout: const Timeout(Duration(minutes: 3)),
        skip: root == null
            ? 'Set ANX_TEST_MODELS to a local model directory'
            : false);
  }
  test('E5 finds the ending ahead of a misleading early mention', () async {
    final installer = ModelInstall(supportDirectory: () async => dir);
    const model = LocalModel.e5;
    await installer.importFiles(
        model, [File('$root/e5/model.onnx'), File('$root/e5/tokenizer.json')]);
    final job = LocalIndex(installer: installer);
    addTearDown(job.dispose);
    expect(await job.start(book, model), isTrue);
    final result = await ReaderMatches.find(
        book, '林舟最后会死吗', ReaderSearchMode.semantic,
        model: () async => model, encode: job.encodeQuery);
    expect(result.passages.first.text, contains('病逝'));
    expect(result.passages[1].text, contains('人们传说'));
  },
      skip: root == null
          ? 'Set ANX_TEST_MODELS to a local model directory'
          : false);
}
