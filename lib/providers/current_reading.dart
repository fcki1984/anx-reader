import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'current_reading.g.dart';

@Riverpod(keepAlive: true)
class CurrentReading extends _$CurrentReading {
  @override
  CurrentReadingState build() {
    return const CurrentReadingState();
  }

  void Function(Book, BookPassage)? _resumeCitation;

  void Function(Book, BookPassage)? get resumeCitation => _resumeCitation;

  void start(CurrentReadingState newState,
      {void Function(Book, BookPassage)? resumeCitation}) {
    _resumeCitation = resumeCitation;
    state = newState.copyWith(isReading: true);
  }

  void update({
    String? cfi,
    double? percentage,
    String? chapterTitle,
    String? chapterHref,
    int? chapterCurrentPage,
    int? chapterTotalPages,
  }) {
    if (state.book == null) {
      return;
    }
    state = state.copyWith(
      cfi: cfi ?? state.cfi,
      percentage: percentage ?? state.percentage,
      chapterTitle: chapterTitle ?? state.chapterTitle,
      chapterHref: chapterHref ?? state.chapterHref,
      chapterCurrentPage: chapterCurrentPage ?? state.chapterCurrentPage,
      chapterTotalPages: chapterTotalPages ?? state.chapterTotalPages,
    );
  }

  void finish() {
    _resumeCitation = null;
    state = state.copyWith(isReading: false);
    AnxLog.info('CurrentReading: finish reading ${state.book?.title}');
  }

  bool get isReading => state.isReading;
}
