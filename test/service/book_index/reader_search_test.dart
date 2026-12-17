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
import 'package:archive/archive.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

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
    _writeEpub(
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
      'EPUB keywords can bridge a split in one text node and restore its source',
      () async {
    final body = '${'水' * 598}长江大桥旁边是学校。';
    _writeEpub(book.fileFullPath, '<p>$body</p><p>$body</p>');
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
    _writeEpub(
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
    final rows = _writeAdjacentBook(book.fileFullPath);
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
      expect(followUp.toString(), isNot(contains(row[4])));
      expect(sources.evidence!.citations, hasLength(2));
      for (final c in sources.evidence!.citations) {
        final passage =
            await BookIndex.instance.resolve(book, c.locator, c.digest);
        expect(c.quote(passage!), contains(row[c.number + 1]));
      }
    }
  });

  test('context keeps the closest text and complete Unicode characters',
      () async {
    final prior = '甲' * 99;
    final next = '乙' * 96;
    _writeEpub(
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
    _writeEpub(book.fileFullPath,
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
      _writeEpub(book.fileFullPath, chapter.toString(), toc: toc.toString());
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
  for (final (fixture, minimum, maxWrong, topFive) in [
    ('adjacent', 11, 0, 11),
    ('adjacent_unseen', 12, 0, 12),
    ('adjacent_confirmation', 9, 1, 10),
    ('adjacent_blind', 8, 1, 10),
    ('adjacent_audit', 6, 3, 9),
  ]) {
    test(
        'automatic search links identity and event with both models ($fixture)',
        () async {
      final rows = _writeAdjacentBook(book.fileFullPath, fixture: fixture);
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

void _writeEpub(String path, String content, {String toc = ''}) {
  final archive = Archive();
  for (final entry in {
    'META-INF/container.xml': '<container><rootfiles>'
        '<rootfile full-path="package.opf"/></rootfiles></container>',
    'package.opf': '''
      <package><metadata/><manifest>
        <item id="part" href="part.xhtml" media-type="application/xhtml+xml"/>
        <item id="nav" href="toc.xhtml" properties="nav"/>
      </manifest><spine><itemref idref="part"/></spine></package>
    ''',
    if (toc.isNotEmpty)
      'toc.xhtml': '<html><body><nav>$toc</nav></body></html>',
    'part.xhtml': '<html xmlns="http://www.w3.org/1999/xhtml">'
        '<head><title>文档标题</title></head><body>$content</body></html>',
  }.entries) {
    archive.addFile(ArchiveFile.string(entry.key, entry.value));
  }
  File(path).writeAsBytesSync(ZipEncoder().encode(archive));
}

List<List<String>> _writeAdjacentBook(String path,
    {String fixture = 'adjacent'}) {
  final rows = File('test/fixtures/embedding_bench/$fixture.tsv')
      .readAsLinesSync()
      .skip(1)
      .map((s) => s.split('\t'))
      .toList();
  final body = StringBuffer(), toc = StringBuffer();
  for (final (i, row) in rows.indexed) {
    final (first, last) = i.isEven ? (row[2], row[3]) : (row[3], row[2]);
    body.write('<h1 id="a$i">记录</h1><p>$first</p><h2>附录</h2><p>$last</p>'
        '<h1 id="b$i">记录</h1><p>${row[4]}</p>');
    toc.write('<a href="part.xhtml#a$i">记录</a><a href="part.xhtml#b$i">记录</a>');
  }
  _writeEpub(path, body.toString(), toc: toc.toString());
  return rows;
}
