import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'book_toc.g.dart';

@Riverpod(keepAlive: true)
class BookToc extends _$BookToc {
  @override
  List<TocItem> build() {
    // The outline arrives asynchronously. Never expose the previous book's
    // contents while a reader or an AI tool is waiting for the new book.
    ref.watch(currentReadingProvider
        .select((reading) => reading.isReading ? reading.book?.id : null));
    return const [];
  }

  void setToc(List<TocItem> tocItems, {int? bookId}) {
    final current = ref.read(currentReadingProvider);
    if (bookId != null &&
        current.book != null &&
        (!current.isReading || current.book!.id != bookId)) {
      return;
    }
    state = tocItems;
  }

  Future<void> refresh(String bookId) async {
    epubPlayerKey.currentState?.refreshToc();
  }
}
