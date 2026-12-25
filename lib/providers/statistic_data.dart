import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/statistic_data_model.dart';
import 'package:flutter/cupertino.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'statistic_data.g.dart';

@riverpod
class StatisticData extends _$StatisticData {
  ChartMode _mode = ChartMode.week;
  bool _isSelectingDay = false;
  DateTime _date = DateTime.now();

  ChartMode get selectedMode => _mode;

  // A second period selection during a pending load changes the selected tab.
  @override
  bool updateShouldNotify(AsyncValue<StatisticDataModel> previous,
          AsyncValue<StatisticDataModel> next) =>
      true;

  void setMode(ChartMode mode) {
    _mode = mode;
    _isSelectingDay = false;
    ref.invalidateSelf();
  }

  void setIsSelectingDay(bool value, DateTime date) {
    _isSelectingDay = value;
    setDate(date);
  }

  void setDate(DateTime date) {
    _date = date;
    ref.invalidateSelf();
  }

  void touchMonth(int index) {
    _date = DateTime(_date.year, index + 1);
    setMode(ChartMode.month);
  }

  void touchDay(int days, int index) {
    final day = days == 7 ? _date.day - _date.weekday + 1 + index : index + 1;
    setIsSelectingDay(true, DateTime(_date.year, _date.month, day));
  }

  // Riverpod retains the previous result while rebuilding and discards late
  // completions, including a failed query overtaken by a newer selection.
  @override
  Future<StatisticDataModel> build() =>
      _fetchData(_mode, _isSelectingDay, _date);

  Future<StatisticDataModel> _fetchData(
    ChartMode mode,
    bool isSelectingDay,
    DateTime date,
  ) async {
    return StatisticDataModel(
      mode: mode,
      isSelectingDay: isSelectingDay,
      date: date,
      readingTime: await _getReadingTime(mode, date),
      xLabels: _getxLabels(mode, date),
      bookReadingTime: await _getBookReadingTime(isSelectingDay, mode, date),
    );
  }

  Future<List<int>> _getReadingTime(ChartMode mode, DateTime date) {
    final readingTimeMap = {
      ChartMode.week: () => readingTimeDao.selectReadingTimeOfWeek(date),
      ChartMode.month: () => readingTimeDao.selectReadingTimeOfMonth(date),
      ChartMode.year: () => readingTimeDao.selectReadingTimeOfYear(date),
      ChartMode.heatmap: () => Future.value([0]),
    };
    return readingTimeMap[mode]!();
  }

  List<String> _getxLabels(ChartMode mode, DateTime date) {
    BuildContext context = navigatorKey.currentContext!;
    final labelGenerators = {
      ChartMode.week: () => [
            L10n.of(context).statisticMonday,
            L10n.of(context).statisticTuesday,
            L10n.of(context).statisticWednesday,
            L10n.of(context).statisticThursday,
            L10n.of(context).statisticFriday,
            L10n.of(context).statisticSaturday,
            L10n.of(context).statisticSunday,
          ],
      ChartMode.month: () {
        final daysInMonth = DateTime(date.year, date.month + 1, 0).day;
        return List.generate(daysInMonth,
            (i) => (i + 1) % 5 == 0 || i == 0 ? (i + 1).toString() : '');
      },
      ChartMode.year: () => List.generate(12, (i) => (i + 1).toString()),
      ChartMode.heatmap: () => [''],
    };
    return labelGenerators[mode]!();
  }

  Future<List<Map<Book, int>>> _getBookReadingTime(
    bool isSelectingDay,
    ChartMode mode,
    DateTime date,
  ) {
    if (isSelectingDay) {
      return readingTimeDao.selectBookReadingTimeOfDay(date);
    } else {
      final bookReadingTimeMap = {
        ChartMode.week: () => readingTimeDao.selectBookReadingTimeOfWeek(date),
        ChartMode.month: () =>
            readingTimeDao.selectBookReadingTimeOfMonth(date),
        ChartMode.year: () => readingTimeDao.selectBookReadingTimeOfYear(date),
        ChartMode.heatmap: () => readingTimeDao.selectBookReadingTimeOfAll(),
      };
      return bookReadingTimeMap[mode]!();
    }
  }
}
