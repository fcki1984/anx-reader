import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('updating the directory leaves body search results intact', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final result = SearchResultModel(
      label: 'Chapter One',
      cfi: '',
      subitems: [
        SearchResultSubitemModel(
          cfi: 'epubcfi(/6/2!/4/2/1:0)',
          pre: 'the ',
          match: 'river',
          post: ' bends',
        ),
      ],
    );
    container.read(tocSearchProvider.notifier).start('river');
    container.read(tocSearchProvider.notifier).addResult(result);

    final directory = [
      TocItem(
        id: 'one',
        href: 'one.xhtml',
        label: 'Chapter One',
        level: 0,
        startPage: 0,
        startPercentage: 0,
        subitems: const [],
      ),
    ];
    container.read(bookTocProvider.notifier).setToc(directory);

    expect(container.read(bookTocProvider), same(directory));
    expect(container.read(tocSearchProvider).results, [result]);
    expect(container.read(tocSearchProvider).query, 'river');
  });
}
