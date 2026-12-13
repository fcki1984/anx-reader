import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/epub_extractor.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory dir;
  late String database;
  late String path;
  const key = '11:abc';

  setUp(() {
    dir = Directory.systemTemp.createTempSync('anx-chapters-');
    database = '${dir.path}/book_index.db';
    path = '${dir.path}/sample.epub';
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('same-title TOC entries isolate summaries and keep their subheadings',
      () async {
    _writeEpub(path, '''
      <section id="one"><h1>开头</h1><p>第一段文字</p>
        <h2>小标题</h2><p>同章补充</p>
      </section>
      <hr/><hr/><hr/>
      <a name="two"></a><h1>结尾</h1><p>第二段文字</p>
      <h2>小标题</h2><p>第二章补充</p>
    ''', toc: '''
      <a href="part.xhtml#one">同名</a>
      <a href="part.xhtml#two">同名</a>
    ''');
    final passages = await extractEpub(path);
    final store = PassageStore(database);
    addTearDown(store.close);
    store.replace(key, passages);
    final first = store.search(key, '同章补充').first;
    final second = store.search(key, '第二章补充').first;
    expect(first.chapter, '同名');
    expect(second.chapter, first.chapter);
    expect(first.chapterId, 'epubcfi(/6/2!/4/2)');
    expect(second.chapterId, 'epubcfi(/6/2!/4/10)');
    final a = store.chapter(key, first.locator);
    final b = store.chapter(key, second.locator);
    expect(a.map((p) => p.text), ['开头\n第一段文字', '小标题\n同章补充']);
    expect(b.map((p) => p.text), ['结尾\n第二段文字', '小标题\n第二章补充']);
    for (final locator in [
      second.chapterId!,
      'epubcfi(/6/2[part]!/4/14/1:2)',
      'epubcfi(/6/2!/4,/14/1:2,/18/1:3)',
    ]) {
      expect(
          store.chapter(key, locator).map((p) => p.text), b.map((p) => p.text));
    }
    expect(summaryKey(a.first, 'zh'), summaryKey(first, 'zh'));
    expect(summaryKey(a.first, 'zh'), isNot(summaryKey(b.first, 'zh')));
    expect(summaryKey(a.first, 'zh'), isNot(summaryKey(a.first, 'en')));
    expect(summaryKey(a.first, 'zh'), startsWith('summary:v2:'));
    expect((await extractEpub(path)).map((p) => p.chapterId),
        passages.map((p) => p.chapterId));
  });

  test('missing or broken TOC falls back to heading positions, then the body',
      () async {
    const body = '<h1>同名</h1><p>甲</p><h1>同名</h1><p>乙</p>';
    final store = PassageStore(database);
    addTearDown(store.close);
    for (final toc in ['', '<a href="part.xhtml#missing">无效</a>']) {
      _writeEpub(path, body, toc: toc);
      final passages = await extractEpub(path);
      store.replace(key, passages);
      expect(store.chapter(key, passages.last.locator).single.text, '同名\n乙');
      expect(store.chapter(key, passages.first.locator).single.text, '同名\n甲');
    }
    _writeEpub(path, '<p>${'甲' * 480}</p><p>${'乙' * 480}</p>');
    final all = await extractEpub(path);
    store.replace(key, all);
    expect(all.first.chapter, '文档标题');
    expect(store.chapter(key, all.last.locator), hasLength(2));
  });

  test('generated EPUB CFIs keep read scope inside known completed passages',
      () async {
    final archive = Archive();
    final long = 'crossingNeedle ' * 120;
    for (final entry in {
      'META-INF/container.xml': '<container><rootfiles>'
          '<rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf': '''
        <package><metadata/><manifest>
          <item id="a" href="a.xhtml" media-type="application/xhtml+xml"/>
          <item id="b" href="b.xhtml" media-type="application/xhtml+xml"/>
        </manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>
      ''',
      'a.xhtml':
          '<html><head><title>A</title></head><body><p>$long</p></body></html>',
      'b.xhtml':
          '<html><head><title>B</title></head><body><p>crossingNeedle current</p></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(entry.key, entry.value));
    }
    File(path).writeAsBytesSync(ZipEncoder().encode(archive));
    final passages = await extractEpub(path);
    final store = PassageStore(database);
    addTearDown(store.close);
    store.replace(key, passages);
    final lastSpinePassage = passages.last;
    final previous = store.search(key, 'crossingNeedle',
        scope: PassageScope.read, locator: lastSpinePassage.locator);
    expect(previous.map((p) => p.chapter), everyElement('A'));
    expect(previous, isNotEmpty);
    expect(
        store.search(key, 'crossingNeedle',
            scope: PassageScope.read, locator: 'epubcfi(/6/999!/4/2/1:0)'),
        isEmpty);
    expect(
        store.search(key, 'crossingNeedle',
            scope: PassageScope.read, locator: 'epubcfi(/6/2!/4/not-a-step)'),
        isEmpty);
    expect(
        store.search(key, 'crossingNeedle',
            scope: PassageScope.read, locator: 'epubcfi(/6/2!/4/999999/1:0)'),
        isEmpty);

    final withinFirst = store.search(key, 'crossingNeedle',
        scope: PassageScope.read, locator: 'epubcfi(/6/2!/4/2/1:300)');
    expect(withinFirst, isEmpty);
    final afterFirst = store.search(key, 'crossingNeedle',
        scope: PassageScope.read, locator: 'epubcfi(/6/2!/4/2/1:650)');
    expect(afterFirst.map((p) => p.locator), contains(passages.first.locator));
    expect(
        afterFirst.map((p) => p.locator), isNot(contains(passages[1].locator)));
  });

  test('opening a v1 index restores chapter IDs, cached vectors and PDF pages',
      () async {
    final oldPath = documentPath;
    documentPath = dir.path;
    testCacheDirOverride = dir;
    addTearDown(() {
      documentPath = oldPath;
      testCacheDirOverride = null;
    });
    final book = Book.mock()..filePath = 'sample.epub';
    _writeEpub(book.fileFullPath, '<p id="a">甲内容</p><p id="b">乙内容</p>',
        toc: '<a href="part.xhtml#a">章</a><a href="part.xhtml#b">章</a>');
    final index = BookIndex.instance;
    final fingerprint = await index.ensure(book);
    final old = PassageStore(database);
    final pdf = splitPdfText('丙' * 800, 7).toList();
    old.replace('999:pdf', pdf);
    old.saveVectors(
        fingerprint, 'model', old.missingVectors(fingerprint, 'model'), [
      [1],
      [1]
    ]);
    old.close();
    _asV1(database);

    final upgraded = PassageStore(database);
    expect(upgraded.hasBook(fingerprint), isFalse);
    expect(upgraded.chapter(fingerprint, 'epubcfi(/6/2)'), isEmpty);
    expect(upgraded.hasBook('999:pdf'), isTrue);
    final page = upgraded.chapter('999:pdf', 'epubcfi(/6/14)');
    expect(page, hasLength(2));
    final v1 =
        sha256.convert(utf8.encode(jsonEncode([pdf.first.locator, 'zh'])));
    expect(summaryKey(page.first, 'zh'), 'summary:v1:$v1');
    upgraded.close();
    expect(await index.ensure(book), fingerprint);
    final hit = (await index.search(book, '乙内容')).single;
    expect((await index.chapter(fingerprint, hit.locator)).single.text, '乙内容');
    expect((await index.stats(fingerprint, 'model')).done, 2);
  });

  test(
      'a different v1 chunk triggers a complete rebuild without stale FTS or vectors',
      () async {
    _writeEpub(
        path,
        '<h1>第一章</h1><p>第一段文字</p>'
        '<h1>第二章</h1><p>第二段文字</p>');
    final passages = await extractEpub(path);
    final old = PassageStore(database);
    old.replace(key, [
      passages.first,
      BookPassage(chapter: '第二章', locator: passages.last.locator, text: '旧版内容'),
    ]);
    old.saveVectors(key, 'model', old.missingVectors(key, 'model'), [
      [1],
      [1]
    ]);
    old.close();
    _asV1(database);
    final upgraded = PassageStore(database);
    addTearDown(upgraded.close);
    upgraded.replace(key, passages);
    expect(upgraded.search(key, '旧版内容'), isEmpty);
    expect(
        upgraded.chapter(key, passages.last.locator).single.text, '第二章\n第二段文字');
    expect(upgraded.stats(key, 'model').done, 0);
  });
}

void _asV1(String database) {
  final db = sqlite3.open(database);
  db.execute('ALTER TABLE passages DROP COLUMN chapter_id');
  db.userVersion = 1;
  db.dispose();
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
