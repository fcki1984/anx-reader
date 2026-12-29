import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/cloud_library_search.dart';
import 'package:anx_reader/service/book_index/library_search.dart';
import 'package:crypto/crypto.dart';
import 'package:anx_reader/service/pdf/pdf_background_search_service.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import '../../../integration_test/pdf_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book book;
  final index = BookIndex.instance;
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  const native = 'E2E_SEARCH_TOKEN';
  const lines = [OcrLine(text: '江上云影清晰可见', box: Rect.zero)];
  setUp(() async {
    root = await Directory.systemTemp.createTemp('reader-pdf-edits-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(paths, (_) async => root.path);
    documentPath = root.path;
    Pdfrx.cacheDirectoryPath = root.path;
    testCacheDirOverride = root;
    book = Book.mock()..filePath = 'fixture.pdf';
    await File(book.fileFullPath).writeAsBytes(buildThreePageTestPdf());
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(paths, null);
    testCacheDirOverride = null;
    documentPath = '';
    await root.delete(recursive: true);
  });
  test(
      'saved, synced, and removed edits refresh the cached PDF without changing its edition',
      () async {
    final key = await index.ensure(book);
    final md5 = key.split(':').last;
    final store = OcrStore(md5);
    final before = (await index.literal(key, native)).first!;
    final second = (await index.literal(key, 'LEFT_COL_FIRST_LINE')).first!;
    await index.cacheVectors(key, 'test', [
      before,
      second
    ], [
      [1.0],
      [1.0]
    ]);
    expect(await index.pdfSourcesCurrent(key), isTrue);
    final quote =
        LibraryExcerpt(book, key, native.toLowerCase(), before).citation;
    expect(quote.quote(before), native);
    expect(quote.source?.fingerprint, md5);
    await store.save(1, lines, corrected: true);
    expect(await index.pdfSourcesCurrent(key), isFalse);
    expect(await index.ensure(book), key);
    expect(await index.pdfSourcesCurrent(key), isTrue);
    expect((await index.literal(key, native)).ids, isEmpty);
    final fixed = (await index.literal(key, '江上云影')).first!;
    expect(PdfLocator.decodeOcrAnchor(fixed.locator)?.page, 1);
    expect(PdfLocator.decodeSelectionAnchor(fixed.locator), isNull);
    expect(LibraryExcerpt(book, key, '远山', fixed).citation.quote(fixed),
        fixed.text);
    final sha = (await sha256.bind(File(book.fileFullPath).openRead()).first)
        .toString();
    CloudPassage hit(String digest, int page) => CloudPassage.parse({
          'entityType': 'passage',
          'bookKey': 'md5:$md5',
          'fileSha256': digest,
          'title': book.title,
          'chapter': '第 1 页',
          'format': 'pdf',
          'locator': PdfLocator.encodePageCfi(page),
          'preview': fixed.text,
        }, literal: '江上云影')!;
    expect((await hit(sha, 1).resolve(book))?.locator, fixed.locator);
    expect(await hit(sha, 2).resolve(book), isNull);
    expect(await hit('e' * 64, 1).resolve(book), isNull);
    expect((await index.stats(key, 'test')).done, 1);
    await index.cacheVectors(key, 'test', [
      before
    ], [
      [1.0]
    ]);
    expect((await index.stats(key, 'test')).done, 1);
    expect((await index.resolveExcerpt(book, md5, '云影清晰'))?.locator,
        fixed.locator);
    expect(await index.resolve(book, before.locator, BookCitation.hash(before)),
        isNull);
    final entry = (await OcrStore.edits()).entries.single;
    final uploads = OcrStore.editRevision.value;
    final edit = jsonDecode(entry.value);
    edit['lines'][0]['text'] = '另一端校正的原文';
    await OcrStore.applyEdit(entry.key, jsonEncode(edit));
    expect((await index.search(book, '另一端校正')).single.text, '另一端校正的原文');
    expect(await index.resolve(book, fixed.locator, BookCitation.hash(fixed)),
        isNull);
    expect(await hit(sha, 1).resolve(book), isNull);
    await OcrStore.applyEdit(entry.key, null);
    expect((await index.search(book, native)).single.text, before.text);
    expect((await index.literal(key, '另一端校正')).ids, isEmpty);
    expect(OcrStore.editRevision.value, uploads);
  });

  test(
      'reader fallback uses corrections even if the cached text index has not refreshed',
      () async {
    final key = await index.ensure(book);
    final store = OcrStore(key.split(':').last);
    await store.save(1, lines, corrected: true);
    await store.save(2, const [OcrLine(text: '局部红印', box: Rect.zero)],
        corrected: true, partial: true);
    Future<List> search(String keyword) async {
      final result = await PdfBackgroundSearchService.search(
          book: book,
          keyword: keyword,
          maxResults: 10,
          maxSnippets: 10,
          maxCharacters: 200,
          timeout: const Duration(seconds: 10));
      expect(result['completed'], true);
      return result['results'] as List;
    }

    expect(await search(native), isEmpty);
    final fixed = (await search('云影')).single['matches'].single;
    expect(PdfLocator.decodeOcrAnchor(fixed['cfi']),
        (page: 1, start: 2, end: 4, partial: false));
    final crop = (await search('红印')).single['matches'].single;
    expect(PdfLocator.decodeOcrAnchor(crop['cfi']),
        (page: 2, start: 2, end: 4, partial: true));
    expect(crop['pre'], '局部');
    final original =
        (await search('LEFT_COL_FIRST_LINE')).single['matches'].single;
    expect(PdfLocator.decodeSelectionAnchor(original['cfi'])?.startPage, 2);
    expect(await index.pdfSourcesCurrent(key), isFalse);
  });

  test(
      'cross-chunk correction retains other vectors and restores a verified range',
      () async {
    final key = await index.ensure(book);
    final store = OcrStore(key.split(':').last);
    final before = (await index.literal(key, native)).first!;
    final second = (await index.literal(key, 'LEFT_COL_FIRST_LINE')).first!;
    await index.cacheVectors(key, 'test', [
      before,
      second
    ], [
      [1.0],
      [1.0]
    ]);
    final corrected = '${'甲' * 598}海上日出🚢';
    await store.save(1, [OcrLine(text: corrected, box: Rect.zero)],
        corrected: true);
    await index.ensure(book);
    final hits = await index.literal(key, '海上日出');
    expect(hits.joined, isNotEmpty);
    final joined = hits.first!;
    expect(joined.text, corrected);
    expect(PdfLocator.decodeOcrAnchor(joined.locator)?.end, corrected.length);
    expect(
        (await index.resolve(book, joined.locator, BookCitation.hash(joined)))
            ?.text,
        corrected);
    expect(
        (await index.resolveExcerpt(book, key.split(':').last, '甲海上日出🚢',
                pdfPage: 1, focus: '海上日出'))
            ?.locator,
        joined.locator);
    expect((await index.stats(key, 'test')).done, 1);
    expect(
        (await index.resolve(book, second.locator, BookCitation.hash(second)))
            ?.text,
        second.text);
    final edit = (await OcrStore.edits()).keys.single;
    await OcrStore.applyEdit(edit, null);
    await index.ensure(book);
    expect((await index.stats(key, 'test')).done, 1);
    expect((await index.literal(key, '海上日出')).ids, isEmpty);
  });

  test(
      'a synced crop keeps the device full-page fallback and the two anchors separate',
      () async {
    final key = await index.ensure(book);
    final store = OcrStore(key.split(':').last);
    await store.save(3, lines);
    await store.save(3, const [OcrLine(text: '局部红印', box: Rect.zero)],
        corrected: true, partial: true);
    expect((await store.read(3))?.partial, isTrue);
    final visible = (await store.readForReading(3))!;
    expect(visible.partial, isFalse);
    expect(visible.text, lines.single.text);
    expect(visible.crop?.text, '局部红印');
    expect((await OcrStore.edits()).values.single, isNot(contains('江上云影')));
    await index.ensure(book);
    final machine = (await index.literal(key, '江上云影')).first!;
    final crop = (await index.literal(key, '局部红印')).first!;
    expect(PdfLocator.decodeOcrAnchor(machine.locator)?.partial, isFalse);
    expect(PdfLocator.decodeOcrAnchor(crop.locator)?.partial, isTrue);
    expect((await index.literal(key, '可见局部')).ids, isEmpty);
    await store.clearMachineCache();
    await index.ensure(book);
    expect((await index.literal(key, '江上云影')).ids, isEmpty);
    expect((await index.literal(key, '局部红印')).first?.locator, crop.locator);
  });

  test(
      'machine text supplements scans only and crops are separate searchable passages',
      () async {
    final key = await index.ensure(book);
    final store = OcrStore(key.split(':').last);
    await store.save(1, lines);
    await store.save(3, lines);
    await index.ensure(book);
    expect((await index.literal(key, native)).ids, isNotEmpty);
    final machine = (await index.literal(key, '江上云影')).first!;
    expect(PdfLocator.decodeOcrAnchor(machine.locator)?.page, 3);
    await store.save(1, lines, corrected: true, partial: true);
    await store.clearMachineCache();
    await index.ensure(book);
    expect((await index.literal(key, native)).ids, isNotEmpty);
    final crop = (await index.literal(key, '江上云影')).first!;
    expect(PdfLocator.decodeOcrAnchor(crop.locator)?.partial, true);
    expect(PdfLocator.extractPageNumber(crop.locator), 1);
    expect((await index.chapter(key, crop.locator)).map((p) => p.text),
        [contains(native), crop.text]);
    expect(
        await index.resolve(book, machine.locator, BookCitation.hash(machine)),
        isNull);
  });
}
