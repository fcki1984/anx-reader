import 'package:anx_reader/providers/heatmap_data.dart';
import 'package:anx_reader/providers/statistic_data.dart';
import 'package:anx_reader/widgets/common/refresh_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_heatmap_calendar/flutter_heatmap_calendar.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/utils/date/convert_seconds.dart';

class HeatmapChart extends ConsumerWidget {
  const HeatmapChart({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final statisticData = ref.watch(heatmapDataProvider);

    return RefreshOverlay(
        loading: statisticData.isLoading,
        onRetry: statisticData.hasError
            ? () => ref.invalidate(heatmapDataProvider)
            : null,
        child: HeatMap(
          showColorTip: false,
          blockBorder: Border.all(
            color: Colors.black12,
            style: BorderStyle.solid,
            width: 0.25,
            strokeAlign: BorderSide.strokeAlignOutside,
          ),
          defaultColor: Theme.of(context).colorScheme.surface,
          datasets: statisticData.valueOrNull ?? const {},
          colorMode: ColorMode.opacity,
          showText: false,
          scrollable: true,
          colorsets: {
            1: Theme.of(context).colorScheme.primary,
          },
          onClick: (value) {
            ref
                .read(statisticDataProvider.notifier)
                .setIsSelectingDay(true, value);
            final seconds = statisticData.valueOrNull?[
                    DateTime(value.year, value.month, value.day)] ??
                0;
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(
                  '${value.year}-${value.month.toString().padLeft(2, '0')}-${value.day.toString().padLeft(2, '0')} · ${convertSeconds(seconds)}'),
              duration: const Duration(seconds: 2),
            ));
          },
        ));
  }
}
