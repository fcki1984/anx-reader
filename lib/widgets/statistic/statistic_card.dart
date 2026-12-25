import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/statistic_data.dart';
import 'package:anx_reader/models/statistic_data_model.dart';
import 'package:anx_reader/widgets/common/refresh_overlay.dart';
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

    Widget segmentButton() => Row(
          children: [
            Expanded(
              child: AnxSegmentedButton<ChartMode>(
                segments: segmentButtonItems,
                selected: {
                  ref.read(statisticDataProvider.notifier).selectedMode
                },
                onSelectionChanged: (Set<ChartMode> newSelection) {
                  ref
                      .read(statisticDataProvider.notifier)
                      .setMode(newSelection.first);
                },
              ),
            ),
          ],
        );

    Future<void> changeDate(StatisticDataModel data, {bool? forward}) async {
      final result =
          await AsyncValue.guard(readingTimeDao.selectEarliestReadingDate);
      if (!context.mounted ||
          !identical(ref.read(statisticDataProvider), statisticData)) {
        return;
      }
      if (result.hasError) {
        final l = L10n.of(context);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(l.commonError),
          action: SnackBarAction(
              label: l.commonRetry,
              onPressed: () {
                if (context.mounted) changeDate(data, forward: forward);
              }),
        ));
        return;
      }
      final now = DateTime.now();
      final earliest = result.valueOrNull;
      final first = earliest == null || earliest.isAfter(now) ? now : earliest;
      final date = forward != null
          ? statisticsPeriodDate(
              mode: data.mode,
              current: data.date,
              first: first,
              now: now,
              forward: forward,
            )
          : await showDatePicker(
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
      if (context.mounted &&
          date != null &&
          identical(ref.read(statisticDataProvider), statisticData)) {
        ref.read(statisticDataProvider.notifier).setDate(date);
      }
    }

    Widget barChart(StatisticDataModel data) => SizedBox(
          height: 300,
          child: Column(
            children: [
              Row(
                children: [
                  IconButton(
                    onPressed: () => changeDate(data, forward: false),
                    icon: const Icon(EvaIcons.arrow_ios_back_outline),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: () => changeDate(data),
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
                    onPressed: () => changeDate(data, forward: true),
                    icon: const Icon(EvaIcons.arrow_ios_forward_outline),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: StatisticChart(
                  key: ValueKey((data.mode, data.readingTime.length)),
                  readingTime: data.readingTime,
                  xLabels: data.xLabels,
                ),
              )
            ],
          ),
        );
    final data = statisticData.valueOrNull;
    return FilledContainer(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 5),
      child: Column(
        children: [
          const SizedBox(height: 10),
          segmentButton(),
          const SizedBox(height: 10),
          RefreshOverlay(
            loading: statisticData.isLoading,
            onRetry: statisticData.hasError
                ? () => ref.invalidate(statisticDataProvider)
                : null,
            child: data == null
                ? const SizedBox(height: 300, width: double.infinity)
                : data.mode == ChartMode.heatmap
                    ? const HeatmapChart()
                    : barChart(data),
          ),
        ],
      ),
    );
  }
}
