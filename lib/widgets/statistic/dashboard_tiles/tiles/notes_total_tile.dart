import 'package:anx_reader/providers/notes_statistics.dart';
import 'package:anx_reader/widgets/common/async_skeleton_wrapper.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_base.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_metadata.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_registry.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/widgets/mini_metric.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class NotesTotalTile extends StatisticsDashboardTileBase {
  const NotesTotalTile();

  @override
  StatisticsDashboardTileMetadata get metadata {
    final l10n = l10nLocal;
    return StatisticsDashboardTileMetadata(
      type: StatisticsDashboardTileType.notesTotal,
      title: l10n.tileNotesTotalTitle,
      description: l10n.tileNotesTotalDescription,
      columnSpan: 1,
      rowSpan: 1,
      icon: Icons.note_alt_outlined,
    );
  }

  @override
  Widget buildContent(BuildContext context, WidgetRef ref) {
    final asyncValue = ref.watch(notesStatisticsProvider);

    return AsyncSkeletonWrapper<Map<String, int>>(
      asyncValue: asyncValue,
      mock: const {'thoughts': 30, 'annotations': 90},
      builder: (counts, _) => Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          DashboardMiniMetric(
            value: counts['thoughts'] ?? 0,
            label: l10nLocal.tileThoughtsTotalUnit,
            icon: metadata.icon,
          ),
          DashboardMiniMetric(
            value: counts['annotations'] ?? 0,
            label: l10nLocal.tileAnnotationsTotalUnit,
            icon: metadata.icon,
          ),
        ],
      ),
    );
  }
}
