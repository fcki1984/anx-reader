import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/reading_duration_trend_provider.dart';
import 'package:anx_reader/utils/date/convert_seconds.dart';
import 'package:anx_reader/widgets/common/async_skeleton_wrapper.dart';
import 'package:anx_reader/widgets/statistic/book_reading_chart.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_base.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_metadata.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_registry.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

abstract class _BaseReadingDurationTile extends StatisticsDashboardTileBase {
  const _BaseReadingDurationTile({
    required this.type,
    required this.titleBuilder,
    required this.descriptionBuilder,
    required this.days,
  });

  @override
  final StatisticsDashboardTileType type;
  final String Function(L10n l10n) titleBuilder;
  final String Function(L10n l10n) descriptionBuilder;
  final int days;

  @override
  StatisticsDashboardTileMetadata get metadata {
    final l10n = l10nLocal;
    return StatisticsDashboardTileMetadata(
      type: type,
      title: titleBuilder(l10n),
      description: descriptionBuilder(l10n),
      columnSpan: 2,
      rowSpan: 1,
      icon: Icons.timeline,
    );
  }

  @override
  Widget buildContent(BuildContext context, WidgetRef ref) {
    final asyncValue = ref.watch(readingDurationTrendProvider);
    return AsyncSkeletonWrapper<ReadingDurationTrendData>(
      asyncValue: asyncValue,
      mock: ReadingDurationTrendData.mock(),
      builder: (data, _) => _SelectableReadingDurationBody(
        data: data,
        initialDays: days,
      ),
    );
  }
}

class _SelectableReadingDurationBody extends StatefulWidget {
  const _SelectableReadingDurationBody(
      {required this.data, required this.initialDays});

  final ReadingDurationTrendData data;
  final int initialDays;

  @override
  State<_SelectableReadingDurationBody> createState() =>
      _SelectableReadingDurationBodyState();
}

class _SelectableReadingDurationBodyState
    extends State<_SelectableReadingDurationBody> {
  late int days = widget.initialDays;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final labels = {
      7: l10n.tileReadingDuration7Title,
      30: l10n.tileReadingDuration30Title
    };
    final series =
        days == 7 ? widget.data.lastSevenDays : widget.data.lastThirtyDays;
    final text = Theme.of(context).textTheme;
    final title = Text(l10n.readerTrend, style: text.titleSmall, maxLines: 1);
    final total = Text(convertSeconds(series.totalSeconds),
        style: text.bodyMedium, maxLines: 1);
    return LayoutBuilder(builder: (context, size) {
      final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final compact =
          size.maxHeight < 120 * scale || size.maxWidth < 248 * scale;
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (compact)
          SizedBox(
            height: (size.maxHeight * .62).clamp(0, 52),
            child: Row(children: [
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: AlignmentDirectional.centerStart,
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [title, total]),
                ),
              ),
              Expanded(
                  child: PopupMenuButton<int>(
                initialValue: days,
                onSelected: (value) => setState(() => days = value),
                itemBuilder: (_) => [
                  for (final entry in labels.entries)
                    PopupMenuItem(value: entry.key, child: Text(entry.value)),
                ],
                child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                  Flexible(
                      child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(labels[days]!, style: text.labelLarge))),
                  const Icon(Icons.arrow_drop_down, size: 20),
                ]),
              )),
            ]),
          )
        else ...[
          title,
          Center(
              child: SegmentedButton<int>(
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
            segments: [
              for (final entry in labels.entries)
                ButtonSegment(
                    value: entry.key,
                    label: Text(entry.value,
                        maxLines: 1, overflow: TextOverflow.ellipsis)),
            ],
            selected: {days},
            onSelectionChanged: (value) => setState(() => days = value.first),
          )),
          total,
          const SizedBox(height: 8),
        ],
        Expanded(
            child: BookReadingChart(
          cumulativeValues: series.cumulativeSeconds,
          dailySeconds: _dailyAmounts(series.cumulativeSeconds),
          dates: series.dates,
        )),
      ]);
    });
  }

  List<int> _dailyAmounts(List<int> cumulative) {
    if (cumulative.isEmpty) return const [];
    final daily = <int>[];
    for (var i = 0; i < cumulative.length; i++) {
      if (i == 0) {
        daily.add(cumulative[i]);
      } else {
        final delta = cumulative[i] - cumulative[i - 1];
        daily.add(delta < 0 ? 0 : delta);
      }
    }
    return daily;
  }
}

class ReadingDurationLast7Tile extends _BaseReadingDurationTile {
  ReadingDurationLast7Tile()
      : super(
          type: StatisticsDashboardTileType.readingDurationLast7,
          titleBuilder: (l10n) => l10n.tileReadingDuration7Title,
          descriptionBuilder: (l10n) => l10n.tileReadingDuration7Description,
          days: 7,
        );
}

class ReadingDurationLast30Tile extends _BaseReadingDurationTile {
  ReadingDurationLast30Tile()
      : super(
          type: StatisticsDashboardTileType.readingDurationLast30,
          titleBuilder: (l10n) => l10n.tileReadingDuration30Title,
          descriptionBuilder: (l10n) => l10n.tileReadingDuration30Description,
          days: 30,
        );
}
