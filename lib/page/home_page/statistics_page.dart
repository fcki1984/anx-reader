import 'package:anx_reader/providers/reading_streak_provider.dart';
import 'package:anx_reader/providers/reading_duration_trend_provider.dart';
import 'package:anx_reader/providers/total_reading_time.dart';
import 'package:anx_reader/providers/statictics_summary_value.dart';
import 'package:anx_reader/dao/reading_time_edit.dart';
import 'package:anx_reader/providers/heatmap_data.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/providers/statistic_data.dart';
import 'package:anx_reader/utils/date/convert_seconds.dart';
import 'package:anx_reader/utils/date/week_of_year.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/container/outlined_container.dart';
import 'package:anx_reader/widgets/hint/hint_banner.dart';
import 'package:anx_reader/widgets/statistic/statistic_card.dart';
import 'package:anx_reader/widgets/statistic/statistics_dashboard_title.dart';
import 'package:anx_reader/widgets/statistic/statistics_dashboard.dart';
import 'package:anx_reader/widgets/tips/statistic_tips.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_slidable/flutter_slidable.dart';

class StatisticPage extends StatefulWidget {
  const StatisticPage({super.key, this.controller});

  final ScrollController? controller;

  @override
  State<StatisticPage> createState() => _StatisticPageState();
}

class _StatisticPageState extends State<StatisticPage> {
  late final ScrollController _scrollController =
      widget.controller ?? ScrollController();

  @override
  void dispose() {
    if (widget.controller == null) _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Column(
            children: [
              StatisticsDashboardTitle(),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth > 600) {
                      return Row(
                        children: [
                          Expanded(
                            child: SingleChildScrollView(
                              key: const PageStorageKey('statistics-summary'),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  StatisticsDashboard(),
                                  const StatisticCard(),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 20),
                          Expanded(
                            child: ListView(
                              key: const PageStorageKey('statistics-books'),
                              controller: _scrollController,
                              children: const [
                                DateBooks(),
                              ],
                            ),
                          ),
                        ],
                      );
                    } else {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: ListView(
                                key: const PageStorageKey('home-statistics'),
                                padding: const EdgeInsets.only(bottom: 80),
                                controller: _scrollController,
                                children: const [
                                  StatisticsDashboard(),
                                  StatisticCard(),
                                  SizedBox(height: 20),
                                  DateBooks(),
                                ]),
                          ),
                        ],
                      );
                    }
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class DateBooks extends ConsumerStatefulWidget {
  const DateBooks({super.key});

  @override
  ConsumerState<DateBooks> createState() => _DateBooksState();
}

class _DateBooksState extends ConsumerState<DateBooks> {
  final _undo = <ReadingTimeEdit, String>{};
  bool _saving = false;

  Future<void> _change(Future<void> Function() action) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await action();
      SyncDirtyTracker.instance.markCoreDirty(scheduleDebouncedSync: true);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(L10n.of(context).statisticDeletedRecordsTips)));
      }
    } finally {
      if (mounted) {
        ref.invalidate(heatmapDataProvider);
        ref.invalidate(totalReadingTimeProvider);
        ref.invalidate(bookDetailTimesProvider);
        ref.invalidate(readingStreakProvider);
        ref.invalidate(readingDurationTrendProvider);
        ref.invalidate(
            StaticticsSummaryValueProvider(StatisticType.totalDates));
        ref.invalidate(
            StaticticsSummaryValueProvider(StatisticType.totalBooks));
        final current = ref.read(statisticDataProvider).valueOrNull;
        try {
          if (current != null) {
            await ref
                .read(statisticDataProvider.notifier)
                .setDate(current.date);
          }
        } catch (_) {
          if (mounted) ref.invalidate(statisticDataProvider);
        } finally {
          if (mounted) setState(() => _saving = false);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final statisticData = ref.watch(statisticDataProvider);
    final strings = L10n.of(context);

    Widget dragToDelete(Book book, int seconds, ReadingPeriod period) {
      final range = period.dates.isEmpty
          ? strings.statisticAllTime
          : period.dates.toSet().join(' – ');
      final label =
          '${book.title} · ${strings.commonSecondsFull(seconds)}\n$range';
      final pane = ActionPane(
        motion: const StretchMotion(),
        children: [
          SlidableAction(
            onPressed: _saving
                ? null
                : (_) => _change(() async {
                      final edit = await ReadingTimeEdit.delete(
                          await readingTimeDao.database,
                          bookId: book.id,
                          period: period,
                          expectedSeconds: seconds);
                      _undo[edit] = label;
                    }),
            icon: Icons.delete_outline,
            label: strings.commonDelete,
            backgroundColor: Theme.of(context).colorScheme.errorContainer,
            foregroundColor: Theme.of(context).colorScheme.onErrorContainer,
          ),
        ],
      );
      return Slidable(
        key: ValueKey((book.id, range)),
        startActionPane: pane,
        endActionPane: pane,
        child: BookStatisticItem(bookId: book.id, readingTime: seconds),
      );
    }

    return statisticData.when(
      data: (data) {
        final title = data.isSelectingDay
            ? data.date.toString().substring(0, 10)
            : data.mode == ChartMode.week
                ? weekOfYear(data.date)
                : data.mode == ChartMode.month
                    ? '${data.date.year}.${data.date.month}'
                    : data.mode == ChartMode.year
                        ? data.date.year.toString()
                        : L10n.of(context).statisticAllTime;

        final books = data.bookReadingTime;
        final period =
            ReadingPeriod(data.date, data.mode, day: data.isSelectingDay);
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 10, top: 10, right: 10),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(title,
                    style: Theme.of(context).textTheme.titleLarge,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis),
              ),
            ),
            for (final item in _undo.entries.toList().reversed)
              OutlinedContainer(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(12),
                child: Row(children: [
                  Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                        Text(strings.statisticDeletedRecords,
                            style: Theme.of(context).textTheme.labelLarge),
                        Text(item.value),
                      ])),
                  TextButton(
                      onPressed: _saving
                          ? null
                          : () => _change(() async {
                                await item.key
                                    .undo(await readingTimeDao.database);
                                _undo.remove(item.key);
                              }),
                      child: Text(strings.commonUndo)),
                ]),
              ),
            if (books.isEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 50),
                child: StatisticsTips(),
              )
            else
              Column(
                children: [
                  HintBanner(
                    icon: const Icon(Icons.swipe_left),
                    hintKey: HintKey.statisticsSwipeToDelete,
                    margin: const EdgeInsets.only(bottom: 10),
                    child: Text(L10n.of(context).statisticsSwipeToDeleteHint),
                  ),
                  ...books.map((bookMap) {
                    final book = bookMap.keys.first;
                    final readingTime = bookMap.values.first;
                    return dragToDelete(book, readingTime, period);
                  })
                ],
              ),
          ],
        );
      },
      loading: () => const Center(
        child: CircularProgressIndicator(),
      ),
      error: (error, stack) => Center(
        child: Text('Error: $error'),
      ),
    );
  }
}

class BookStatisticItem extends StatelessWidget {
  const BookStatisticItem(
      {super.key, required this.bookId, required this.readingTime});

  final int bookId;
  final int readingTime;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bookTitleStyle = theme.textTheme.titleMedium;
    final bookAuthorStyle = theme.textTheme.bodySmall;
    final bookReadingTimeStyle = theme.textTheme.titleSmall?.copyWith(
      color: theme.colorScheme.primary,
    );
    return FutureBuilder<Book>(
      future: bookDao.selectBookById(bookId),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.done) {
          return GestureDetector(
            onTap: () {
              Navigator.push(
                  context,
                  MaterialPageRoute(
                      builder: (context) => BookDetail(book: snapshot.data!)));
            },
            child: FilledContainer(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(8.0),
              child: Row(
                children: [
                  Hero(
                      tag: snapshot.data!.coverFullPath,
                      child: BookCover(
                        book: snapshot.data!,
                        height: 108,
                        width: 72,
                        radius: 6,
                      )),
                  const SizedBox(width: 15),
                  Flexible(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(snapshot.data!.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: bookTitleStyle),
                          const SizedBox(height: 10),
                          SizedBox(
                            width: double.infinity,
                            child: Wrap(
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 8,
                              children: [
                                Text(
                                    snapshot.data!.isComic
                                        ? L10n.of(context).shelfComics
                                        : snapshot.data!.author,
                                    style: bookAuthorStyle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis),
                                Text(convertSeconds(readingTime),
                                    style: bookReadingTimeStyle),
                              ],
                            ),
                          ),
                          const SizedBox(height: 20),
                          Row(
                            children: [
                              Expanded(
                                child: LinearProgressIndicator(
                                  value: snapshot.data!.readingPercentage,
                                  backgroundColor:
                                      theme.colorScheme.primaryContainer,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                      Theme.of(context).colorScheme.primary),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Text(
                                  '${(snapshot.data!.readingPercentage * 100).toInt()} %'),
                            ],
                          ),
                        ]),
                  ),
                ],
              ),
            ),
          );
        } else {
          return const CircularProgressIndicator();
        }
      },
    );
  }
}
