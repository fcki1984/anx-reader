import 'package:anx_reader/models/search_result_model.dart';
import 'package:collection/collection.dart';
import 'package:flutter/widgets.dart';

/// Each group contributes one heading and its expanded hits. A single
/// chapter can have thousands of hits, so build rows, not whole groups.
class SearchHits extends StatelessWidget {
  const SearchHits({
    super.key,
    required this.groups,
    required this.rowBuilder,
    this.collapsed = const {},
    this.controller,
  });

  final List<SearchResultModel> groups;
  final Set<SearchResultModel> collapsed;
  final ScrollController? controller;
  final Widget Function(
      BuildContext, SearchResultModel, SearchResultSubitemModel?) rowBuilder;

  @override
  Widget build(BuildContext context) {
    final ends = <int>[];
    var count = 0;
    for (final group in groups) {
      count += 1 + (collapsed.contains(group) ? 0 : group.subitems.length);
      ends.add(count);
    }
    return ListView.builder(
      primary: false,
      controller: controller,
      itemCount: count,
      itemBuilder: (context, index) {
        final i = lowerBound(ends, index + 1);
        final group = groups[i];
        final row = index - (i == 0 ? 0 : ends[i - 1]);
        return rowBuilder(
            context, group, row == 0 ? null : group.subitems[row - 1]);
      },
    );
  }
}
