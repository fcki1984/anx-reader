import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/book_filters.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'reading_completion_provider.g.dart';

@riverpod
class ReadingCompletion extends _$ReadingCompletion {
  @override
  Future<List<Book>> build() async {
    // Listen for refreshed progress, but keep the dashboard independent of
    // search, tag and status filters applied to the shelf.
    final shelf = ref.watch(bookListProvider.notifier);
    await ref.watch(bookListProvider.future);
    final filtered = shelf.library
        .where((book) =>
            book.readingPercentage >= .6 &&
            shelfStatus(book) == ReadingStatusFilter.reading)
        .toList();
    filtered.sort((a, b) => b.readingPercentage.compareTo(a.readingPercentage));
    return filtered.take(5).toList();
  }
}
