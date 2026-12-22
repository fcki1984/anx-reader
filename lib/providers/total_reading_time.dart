import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/models/reading_time.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'total_reading_time.g.dart';

final bookDetailTimeDaoProvider = Provider((ref) => readingTimeDao);

// The reader can finish committing the session after its route has closed.
final bookDetailTimesProvider =
    FutureProvider.autoDispose.family<List<ReadingTime>, int>((ref, id) {
  final dao = ref.watch(bookDetailTimeDaoProvider);
  final recorded = dao.recordedFor(id).listen((_) => ref.invalidateSelf());
  ref.onDispose(recorded.cancel);
  return dao.selectReadingTimeByBookId(id);
});

final bookDetailOrdinalProvider =
    FutureProvider.autoDispose.family<int?, int>((ref, id) async {
  final dao = ref.watch(bookDetailTimeDaoProvider);
  final entries = await ref.watch(bookDetailTimesProvider(id).future);
  if (entries.isEmpty) return null;
  return dao.selectBookOrdinal(id);
});

@riverpod
class TotalReadingTime extends _$TotalReadingTime {
  @override
  Future<int> build() async {
    return _getTotalReadingTime();
  }

  Future<int> _getTotalReadingTime() async {
    return await readingTimeDao.selectTotalReadingTime();
  }

  Future<void> refresh() async {
    state = const AsyncValue.loading();
    state = AsyncValue.data(await _getTotalReadingTime());
  }
}
