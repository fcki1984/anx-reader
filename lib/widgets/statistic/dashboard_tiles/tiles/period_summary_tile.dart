import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_registry.dart';
import 'package:anx_reader/providers/statistic_data.dart';
import 'package:anx_reader/providers/total_reading_time.dart';
import 'package:anx_reader/utils/date/convert_seconds.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_base.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_metadata.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class PeriodSummaryTile extends StatisticsDashboardTileBase {
  const PeriodSummaryTile();

  @override
  get metadata => StatisticsDashboardTileMetadata(
        type: StatisticsDashboardTileType.periodSummary,
        title: l10nLocal.tilePeriodSummaryTitle,
        description: l10nLocal.tilePeriodSummaryDescription,
        columnSpan: 2,
        rowSpan: 1,
        icon: Icons.bar_chart_rounded,
      );

  @override
  Widget buildCorner(BuildContext context, WidgetRef ref) {
    final l10n = L10n.of(context);
    final mode = ref
        .watch(statisticDataProvider.select((data) => data.asData?.value.mode));
    if (mode == null) return const SizedBox.shrink();
    final periodLabel = switch (mode) {
      ChartMode.week => l10n.statisticWeek,
      ChartMode.month => l10n.statisticMonth,
      ChartMode.year => l10n.statisticYear,
      ChartMode.heatmap => l10n.statisticAll,
    };
    return cornerText(context, periodLabel);
  }

  @override
  Widget buildContent(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final period = ref.watch(statisticDataProvider);
    final total = ref.watch(totalReadingTimeProvider);
    if (period.hasError || total.hasError) {
      return const Center(child: Icon(Icons.error_outline));
    }
    final data = period.asData?.value;
    final totalSeconds = total.asData?.value;
    if (data == null || totalSeconds == null) return const SizedBox.shrink();

    final seconds = data.mode == ChartMode.heatmap
        ? totalSeconds
        : data.readingTime.fold<int>(0, (a, b) => a + b);
    final fraction = totalSeconds > 0
        ? (seconds / totalSeconds).clamp(0, 1).toDouble()
        : 0.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
            child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: AlignmentDirectional.centerStart,
          child: Text(convertSeconds(seconds),
              style: theme.textTheme.headlineSmall),
        )),
        Text('${(fraction * 100).toStringAsFixed(1)}%',
            style: theme.textTheme.labelMedium),
        SizedBox(
          width: double.infinity,
          height: 6,
          child: ColoredBox(
            color: theme.colorScheme.surfaceContainerHighest,
            child: FractionallySizedBox(
              alignment: AlignmentDirectional.centerStart,
              widthFactor: fraction,
              child: ColoredBox(color: theme.colorScheme.primary),
            ),
          ),
        ),
      ],
    );
  }
}
