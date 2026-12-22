import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/statistic_data.dart';
import 'package:anx_reader/utils/date/week_of_year.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/anx_segmented_button.dart';
import 'package:anx_reader/widgets/statistic/heatmap_chart.dart';
import 'package:anx_reader/widgets/statistic/statistic_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:iconsx_plus/iconsx_plus.dart';

DateTime statisticsPeriodDate({
  required ChartMode mode,
  required DateTime current,
  required DateTime first,
  required DateTime now,
  required bool forward,
}) {
  final step = forward ? 1 : -1;
  final date = switch (mode) {
    ChartMode.week =>
      DateTime(current.year, current.month, current.day + step * 7),
    ChartMode.month => DateTime(current.year, current.month + step),
    ChartMode.year => DateTime(current.year + step, current.month),
    ChartMode.heatmap => current,
  };
  if (date.isAfter(now) || first.isAfter(now)) return now;
  return date.isBefore(first) ? first : date;
}

class StatisticCard extends ConsumerWidget {
  const StatisticCard({super.key});

  Future<void> _changeDate(
    WidgetRef ref,
    bool isPlus,
    ChartMode currentMode,
    DateTime currentDate,
  ) async {
    final first = await readingTimeDao.selectEarliestReadingDate();
    if (!ref.context.mounted) return;
    final now = DateTime.now();
    ref.read(statisticDataProvider.notifier).setDate(statisticsPeriodDate(
          mode: currentMode,
          current: currentDate,
          first: first ?? now,
          now: now,
          forward: isPlus,
        ));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final statisticData = ref.watch(statisticDataProvider);

    final segmentButtonItems = <SegmentButtonItem<ChartMode>>[
      SegmentButtonItem(
        value: ChartMode.week,
        icon: const Icon(Icons.calendar_view_week),
        label: L10n.of(context).statisticWeek,
      ),
      SegmentButtonItem(
        value: ChartMode.month,
        icon: const Icon(Icons.calendar_month),
        label: L10n.of(context).statisticMonth,
      ),
      SegmentButtonItem(
        value: ChartMode.year,
        icon: const Icon(Icons.calendar_today),
        label: L10n.of(context).statisticYear,
      ),
      SegmentButtonItem(
        value: ChartMode.heatmap,
        icon: const Icon(Icons.grid_view_rounded),
        label: L10n.of(context).statisticAll,
      ),
    ];

    Widget segmentButton(data) => Row(
          children: [
            Expanded(
              child: AnxSegmentedButton<ChartMode>(
                segments: segmentButtonItems,
                selected: {data.mode},
                onSelectionChanged: (Set<ChartMode> newSelection) {
                  ref
                      .read(statisticDataProvider.notifier)
                      .setMode(newSelection.first);
                },
              ),
            ),
          ],
        );

    Widget barChart(data) => SizedBox(
          height: 300,
          child: Column(
            children: [
              Row(
                children: [
                  IconButton(
                    onPressed: () =>
                        _changeDate(ref, false, data.mode, data.date),
                    icon: const Icon(EvaIcons.arrow_ios_back_outline),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: () async {
                      final earliest =
                          await readingTimeDao.selectEarliestReadingDate();
                      if (!context.mounted) return;
                      final now = DateTime.now();
                      final first = earliest == null || earliest.isAfter(now)
                          ? now
                          : earliest;
                      final newDate = await showDatePicker(
                        context: context,
                        initialEntryMode: DatePickerEntryMode.calendarOnly,
                        firstDate: first,
                        lastDate: now,
                        initialDate: data.date.isBefore(first)
                            ? first
                            : data.date.isAfter(now)
                                ? now
                                : data.date,
                      );
                      if (context.mounted && newDate != null) {
                        ref
                            .read(statisticDataProvider.notifier)
                            .setDate(newDate);
                      }
                    },
                    child: Text(
                      data.mode == ChartMode.week
                          ? weekOfYear(data.date)
                          : data.mode == ChartMode.month
                              ? '${data.date.year}.${data.date.month}'
                              : data.date.year.toString(),
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    onPressed: () =>
                        _changeDate(ref, true, data.mode, data.date),
                    icon: const Icon(EvaIcons.arrow_ios_forward_outline),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: statisticData.when(
                  data: (data) => StatisticChart(
                    readingTime: data.readingTime,
                    xLabels: data.xLabels,
                  ),
                  loading: () => const Center(
                    child: CircularProgressIndicator(),
                  ),
                  error: (error, stack) => Center(
                    child: Text('Error: $error'),
                  ),
                ),
              )
            ],
          ),
        );
    return AnimatedSize(
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutBack,
      alignment: Alignment.topCenter,
      child: FilledContainer(
        padding: const EdgeInsets.fromLTRB(10, 0, 10, 5),
        child: statisticData.when(
            data: (data) => Column(
                  children: [
                    const SizedBox(height: 10),
                    segmentButton(data),
                    const SizedBox(height: 10),
                    if (data.mode == ChartMode.heatmap) const HeatmapChart(),
                    if (data.mode != ChartMode.heatmap) barChart(data),
                    // HeatmapChart(),
                  ],
                ),
            loading: () => const Center(
                  child: CircularProgressIndicator(),
                ),
            error: (error, stack) => throw error),
      ),
    );
  }
}
