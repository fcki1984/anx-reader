import 'dart:async';
import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/ai/reading_guide.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_test/flutter_test.dart';

TocItem _chapter(String title, [List<TocItem> children = const []]) => TocItem(
      id: title,
      href: 'chapter.html',
      label: title,
      subitems: children,
      level: 0,
      startPage: 0,
      startPercentage: 0,
    );

void main() {
  final book = Book.mock().copyWith(id: 5, title: 'Notebook', md5: 'one');
  final toc = [
    _chapter('Volume', [_chapter('Visible chapter')])
  ];

  setUp(() {
    final dir = Directory.systemTemp.createTempSync('anx-guide-');
    testCacheDirOverride = dir;
    addTearDown(() {
      testCacheDirOverride = null;
      dir.deleteSync(recursive: true);
    });
  });

  test(
      'guides persist locally by edition and failed regeneration leaves a readable guide',
      () async {
    final result = Completer<String>();
    final requests = <ReadingGuideInput>[];
    final service = ReadingGuideService(
      samples: (_) async => const [],
      complete: (input) {
        requests.add(input);
        return result.future;
      },
    );
    expect(await service.read(book), isNull);
    final first = service.generate(book, toc, 'zh-CN');
    final second = service.generate(book, toc, 'zh-CN');
    expect(service.isGenerating(book), isTrue);
    result.complete('<think>private</think>\nRead the first chapter.');
    expect(await first, 'Read the first chapter.');
    expect(await second, 'Read the first chapter.');
    expect(service.isGenerating(book), isFalse);
    expect(requests, hasLength(1));
    expect(requests.single.contents, ['Volume', '  Visible chapter']);
    final reopened = ReadingGuideService(
      samples: (_) async => const [],
      complete: (_) async => '<think>missing answer</think>',
    );
    expect(await reopened.read(book), 'Read the first chapter.');
    expect(await reopened.read(book.copyWith(id: 6)), isNull);
    expect(await reopened.read(book.copyWith(md5: 'two')), isNull);
    await expectLater(reopened.generate(book, toc, 'en'), throwsStateError);
    expect(await reopened.read(book), 'Read the first chapter.');
  });

  test('a book without text or outline never triggers a remote request',
      () async {
    final service = ReadingGuideService(
      samples: (_) async => const [],
      complete: (_) async => fail('No evidence, no request'),
    );
    await expectLater(
        service.generate(book, const [], 'en'), throwsA(isA<NoBookText>()));
    expect(await service.read(book), isNull);
  });

  test('samples prefer prose from this book and preserve reading order', () {
    final store = PassageStore('${testCacheDirOverride!.path}/book_index.db');
    addTearDown(store.close);
    store.replace('1:book-a', [
      for (int page = 1; page <= 24; page++) ...[
        ...splitPdfText('Heading', page),
        ...splitPdfText('Page $page body. ${'Text ' * 45}', page),
      ],
    ]);
    store.replace('2:book-b', splitPdfText('Different book', 1).toList());
    final samples = store.guideSamples('1:book-a');
    expect(samples, hasLength(8));
    expect(samples.first.text, startsWith('Page 1 body.'));
    expect(samples.last.text, startsWith('Page 22 body.'));
    expect(store.guideSamples('2:book-b').single.text, 'Different book');
    expect(store.guideSamples('unknown'), isEmpty);
    final input = ReadingGuideInput(book, const [], samples, 'zh-TW');
    final messages = input.messages(768);
    expect(messages.first.contentAsString, contains('zh-TW'));
    expect(messages.last.contentAsString, contains('Page 1 body.'));
    expect(messages.last.contentAsString, isNot(contains('Different book')));
    expect(messages.map(AiContextWindow.messageCost).reduce((a, b) => a + b),
        lessThanOrEqualTo(768));
  });

  test(
      'long Chinese outlines leave room for actual prose within the model budget',
      () {
    final input = ReadingGuideInput(
        book,
        [
          _chapter('首章'),
          for (int i = 0; i < 900; i++) _chapter('第$i章  旅途 📚'),
        ],
        [
          ...splitPdfText('这是第一段真实正文。${'内容' * 480}', 2),
        ],
        'zh-CN');
    final messages = input.messages(768);
    expect(messages.last.contentAsString, contains('首章'));
    expect(messages.last.contentAsString, contains('这是第一段真实正文。'));
    expect(messages.map(AiContextWindow.messageCost).reduce((a, b) => a + b),
        lessThanOrEqualTo(768));
  });
}
