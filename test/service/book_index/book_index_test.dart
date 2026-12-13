import 'dart:io';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/embedding_client.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
      'book index supports concurrent opening, cached vectors, invalidation and deletion',
      () async {
    final dir = Directory.systemTemp.createTempSync('anx-index-');
    final old = documentPath;
    documentPath = dir.path;
    testCacheDirOverride = dir;
    final book = Book.mock()..filePath = 'sample.epub';
    void write(String text) {
      final zip = Archive();
      for (final entry in {
        'META-INF/container.xml':
            '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
        'package.opf':
            '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/></spine></package>',
        'a.xhtml':
            '<html><head><title>测试章节</title></head><body><p>$text</p></body></html>',
      }.entries) {
        zip.addFile(ArchiveFile.string(entry.key, entry.value));
      }
      File(book.fileFullPath).writeAsBytesSync(ZipEncoder().encode(zip));
    }

    final index = BookIndex.instance;
    final dio = Dio();
    final requests = <List<String>>[];
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
      expect(options.uri.toString(), 'https://example.test/v1/embeddings');
      final input = List<String>.from(options.data['input'] as List);
      requests.add(input);
      handler.resolve(Response(
          requestOptions: options,
          statusCode: 200,
          data: <String, dynamic>{
            'data': [
              for (int i = input.length - 1; i >= 0; i--)
                {
                  'index': i,
                  'embedding': [1, 0]
                }
            ]
          }));
    }));
    final client = EmbeddingClient(
        AiProvider(
            id: 'id',
            title: 'test',
            protocol: AiProtocol.openai,
            url: 'https://example.test/v1/chat/completions',
            createdAt: DateTime.now()),
        'sample',
        dio: dio);
    try {
      write('春天到了，屋檐下飞来一只燕子。');
      await Future.wait([index.warmUp(book), index.warmUp(book)]);
      final key = await index.ensure(book);
      final source = (await index.search(book, '燕子')).single;
      expect(
          (await index.search(book, '燕子',
                  scope: PassageScope.chapter,
                  locator: source.locator,
                  semantic: client))
              .single
              .text,
          source.text);
      expect(requests, isEmpty);
      expect(
          (await index.chapter(key, source.locator)).first.text, source.text);
      expect(
          (await index.nearby(book, '燕子', locator: source.locator)).first.text,
          source.text);
      expect(requests, isEmpty);
      for (int i = 0; i < 2; i++) {
        expect((await index.search(book, 'bird', semantic: client)).single.text,
            source.text);
      }
      expect(requests, [
        ['bird'],
        [source.text],
        ['bird']
      ]);
      await index.cacheVectors(key, 'offline', [
        source
      ], [
        [1, 0]
      ]);
      final inventory = await index.inventory();
      expect(inventory.keys, [book.id]);
      final info = inventory[book.id]!;
      expect(info.total, 1);
      expect(info.models, {client.key: 1, 'offline': 1});
      expect(info.bytes, (await index.stats(key, 'offline')).bytes);
      expect(await index.inventory(bookId: 99), isEmpty);
      final file = File(book.fileFullPath);
      final original = await file.readAsBytes();
      await file.delete();
      await expectLater(
          index.rebuild(book), throwsA(isA<FileSystemException>()));
      expect((await index.inventory(bookId: book.id))[book.id]!.models,
          info.models);
      await file.writeAsBytes(original);
      expect(await index.rebuild(book), key);
      expect((await index.inventory())[book.id]!.models, isEmpty);
      expect(requests, hasLength(3));
      write('替换后的全书内容。');
      expect(await index.ensure(book), isNot(key));
      expect(await index.chapter(key, source.locator), isEmpty);
      expect(await index.search(book, '燕子'), isEmpty);
      final key2 = await index.ensure(book);
      await index.remove(book.id);
      expect(await index.chapter(key2, source.locator), isEmpty);
    } finally {
      client.cancel();
      documentPath = old;
      testCacheDirOverride = null;
      dir.deleteSync(recursive: true);
    }
  });

  test('only real source numbers can be followed', () {
    final parts = citationParts('A[1][2] B[0] [9] C', 2).toList();
    expect(parts.where((p) => p.index != null).map((p) => p.index), [0, 1]);
    expect(parts.map((p) => p.text).join(), 'A[1][2] B[0] [9] C');
  });

  test('PDF passages preserve page offsets and surrogate pairs', () {
    final page = '${'a' * 599}😀第2段';
    final chunks = splitPdfText(page, 4).toList();
    expect(chunks.first.text.length, 599);
    expect(chunks.last.text, '😀第2段');
    expect(chunks.map((p) => p.text).join(), page);
  });
}
