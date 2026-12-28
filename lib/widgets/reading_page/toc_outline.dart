import 'dart:math' as math;

import 'package:anx_reader/models/toc_item.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

typedef TocRowBuilder = Widget Function(
  BuildContext context,
  TocItem item,
  List<TocItem> ancestors,
  bool selected,
  bool expanded,
  VoidCallback? toggle,
);

/// Owned by one open drawer. Leaving the outline for search or bookmarks
/// must not discard the reader's place or reopen a manually collapsed volume.
class TocOutline {
  TocOutline({this.expandAll = false});

  final bool expandAll;
  final _expanded = <(String, String, String)>{};
  List<TocItem> _items = const [];
  List<TocItem> _path = const [];
  String? _href;
  String _query = '';
  String _previousFilter = '';
  bool _browsing = false;
  bool _dirty = true;
  bool _locateOnClear = false;
  List<TocItem> _visible = const [];
  final _parents = <TocItem, List<TocItem>>{};
  _Anchor _normal = _Anchor(0);
  _Anchor _filtered = _Anchor(0);

  (String, String, String) _key(TocItem item) =>
      (item.id, item.href, item.label);

  List<TocItem>? _find(List<TocItem> items, String href) {
    for (final item in items) {
      if (item.href == href) return [item];
      if (item.subitems.isEmpty) continue;
      final child = _find(item.subitems, href);
      if (child != null) return [item, ...child];
    }
    return null;
  }

  void _flatten() {
    _parents.clear();
    if (_query.isEmpty && _expanded.isEmpty && !expandAll) {
      // Flat books can use the original chapters directly. Even for a nested
      // outline, don't allocate thought paths or hash IDs for off-screen rows.
      _visible = _items;
      return;
    }
    final rows = <TocItem>[];
    void visit(List<TocItem> items, List<TocItem> ancestors) {
      for (final item in items) {
        if (_query.isEmpty || item.label.toLowerCase().contains(_query)) {
          rows.add(item);
          if (ancestors.isNotEmpty) _parents[item] = ancestors;
        }
        if (item.subitems.isNotEmpty &&
            (expandAll ||
                _query.isNotEmpty ||
                _expanded.contains(_key(item)))) {
          visit(item.subitems, [...ancestors, item]);
        }
      }
    }

    visit(_items, const []);
    _visible = rows;
  }

  void locate() {
    _browsing = false;
    _href = null;
  }

  void _update(List<TocItem> items, String href, String query) {
    final changed = !identical(_items, items);
    if (changed) {
      // The reader can publish the native outline twice while the user's
      // heading rules load. Keep the viewport if it is the same outline.
      final same = _browsing && listEquals(_items, items);
      _items = items;
      if (!same) {
        _dirty = true;
        _normal = _Anchor(0);
        _filtered = _Anchor(0);
        _browsing = false;
        _locateOnClear = false;
      }
    }
    if (_query != query) {
      _query = query;
      _dirty = true;
      if (query.isNotEmpty && query != _previousFilter) {
        _previousFilter = query;
        _filtered = _Anchor(0);
      }
    }
    final moved = changed || _href != href;
    if (moved) {
      _href = href;
      _path = href.isEmpty ? const [] : _find(items, href) ?? const [];
    }
    final locate = moved && !_browsing && _path.isNotEmpty;
    if (locate) {
      for (final item in _path) {
        if (item.subitems.isNotEmpty && _expanded.add(_key(item))) {
          _dirty = true;
        }
      }
    }
    if (_dirty) {
      _flatten();
      _dirty = false;
    }
    if (locate) _locateOnClear = true;
    if (_locateOnClear && query.isEmpty && _path.isNotEmpty) {
      _normal = _Anchor(_visible.indexOf(_path.last));
      _locateOnClear = false;
      // The first valid position owns the opening frame. Later progress
      // (also while viewing bookmarks) only moves the current-page marker.
      _browsing = true;
    }
  }

  Widget build({
    required List<TocItem> items,
    required String currentHref,
    required TocRowBuilder itemBuilder,
    String filter = '',
    Object? Function(TocItem)? marker,
  }) {
    _update(items, currentHref, filter.trim().toLowerCase());
    return StatefulBuilder(builder: (context, setState) {
      final anchor = _query.isEmpty ? _normal : _filtered;
      return Listener(
        onPointerDown: (_) => _browsing = true,
        onPointerSignal: (_) => _browsing = true,
        child: _OutlineViewport(
          key: ObjectKey(anchor),
          anchor: anchor,
          itemCount: _visible.length,
          itemBuilder: (context, index) {
            final item = _visible[index];
            final ancestors = _parents[item] ?? const <TocItem>[];
            final selected = _path.contains(item);
            Widget row(bool expanded, VoidCallback? toggle) {
              Widget buildRow(BuildContext context) => itemBuilder(
                  context, item, ancestors, selected, expanded, toggle);
              if (marker == null) return buildRow(context);
              return _ChapterRow(
                  data: (item, ancestors, selected, expanded, marker(item)),
                  builder: buildRow);
            }

            if (item.subitems.isEmpty || expandAll) {
              return row(expandAll, null);
            }
            final expanded = _expanded.contains(_key(item));
            return Builder(builder: (context) {
              void toggle() {
                final box = context.findRenderObject()! as RenderBox;
                final viewport = RenderAbstractViewport.of(box) as RenderBox;
                final top =
                    box.localToGlobal(Offset.zero, ancestor: viewport).dy;
                setState(() {
                  if (expanded) {
                    _expanded.remove(_key(item));
                  } else {
                    _expanded.add(_key(item));
                  }
                  if (_query.isEmpty) {
                    _normal = _Anchor(index, -top);
                    _flatten();
                  }
                });
              }

              return row(expanded, toggle);
            });
          },
        ),
      );
    });
  }
}

// Retain the rendered subtree only while this row is mounted. A progress
// update changes the former/current markers, not every nearby title.
// The builder may read inherited styles, so refresh on dependency changes.
class _ChapterRow extends StatefulWidget {
  const _ChapterRow({required this.data, required this.builder});
  final Object data;
  final WidgetBuilder builder;

  @override
  State<_ChapterRow> createState() => _ChapterRowState();
}

class _ChapterRowState extends State<_ChapterRow> {
  Widget? _content;

  @override
  void didUpdateWidget(_ChapterRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.data != oldWidget.data) _content = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _content = null;
  }

  @override
  Widget build(BuildContext context) => _content ??= widget.builder(context);
}

class _Anchor {
  _Anchor(this.index, [this.pixels = 0]);
  int index;
  double pixels;
}

/// A regular sliver list on each side of the chapter. The center is laid out
/// first, so even variable-height rows need no estimated offsets or second
/// jump. Scrolling does not walk and measure every cached child after a frame.
class _OutlineViewport extends StatefulWidget {
  const _OutlineViewport({
    required super.key,
    required this.anchor,
    required this.itemCount,
    required this.itemBuilder,
  });

  final _Anchor anchor;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  @override
  State<_OutlineViewport> createState() => _OutlineViewportState();
}

class _OutlineViewportState extends State<_OutlineViewport> {
  final _before = GlobalKey();
  late final _controller = _OutlineController(widget.anchor.pixels);
  late final _pivot = widget.anchor.index.clamp(0, widget.itemCount);

  @override
  void deactivate() {
    // When search replaces the outline, save a nearby row and its displacement.
    // Restoring a large pixel offset alone would lay out all rows between
    // the original chapter and the reader's new position. No per-frame work.
    if (_controller.hasClients) {
      final offset = _controller.offset;
      final reverse = offset < 0;
      final key = reverse ? _before : _controller.center;
      final list = key.currentContext?.findRenderObject() as RenderSliverList?;
      final row = list?.firstChild;
      if (list != null && row != null && row.hasSize) {
        final i = list.indexOf(row);
        final start = list.childScrollOffset(row);
        if (start != null) {
          widget.anchor.index = reverse ? _pivot - i - 1 : _pivot + i;
          widget.anchor.pixels =
              reverse ? offset + start + row.size.height : offset - start;
        }
      }
    }
    super.deactivate();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pivot = _pivot;
    return CustomScrollView(
      controller: _controller,
      center: _controller.center,
      semanticChildCount: widget.itemCount,
      slivers: [
        if (pivot > 0)
          SliverList(
            key: _before,
            delegate: SliverChildBuilderDelegate(
              (context, i) => widget.itemBuilder(context, pivot - i - 1),
              childCount: pivot,
              semanticIndexCallback: (_, i) => pivot - i - 1,
            ),
          ),
        SliverList(
          key: _controller.center,
          delegate: SliverChildBuilderDelegate(
            (context, i) => widget.itemBuilder(context, pivot + i),
            childCount: widget.itemCount - pivot,
            semanticIndexOffset: pivot,
          ),
        ),
      ],
    );
  }
}

class _OutlineController extends ScrollController {
  _OutlineController(double pixels)
      : super(initialScrollOffset: pixels, keepScrollOffset: false);

  final center = GlobalKey();

  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics,
          ScrollContext context, ScrollPosition? oldPosition) =>
      _OutlinePosition(
        center,
        physics: physics,
        context: context,
        initialPixels: initialScrollOffset,
        oldPosition: oldPosition,
      );
}

class _OutlinePosition extends ScrollPositionWithSingleContext {
  _OutlinePosition(this.center,
      {required super.physics,
      required super.context,
      required super.initialPixels,
      super.oldPosition})
      : super(keepScrollOffset: false);

  final GlobalKey center;

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    // Flutter keeps zero in a centered viewport's range. At the end of a
    // book there may be less than a screen after the pivot. Fill the space
    // with preceding rows in this same layout, including for a short book.
    if (maxScrollExtent == 0 && minScrollExtent < 0) {
      final sliver = center.currentContext!.findRenderObject()! as RenderSliver;
      maxScrollExtent = math.max(
          minScrollExtent, sliver.geometry!.scrollExtent - viewportDimension);
    }
    if (!haveDimensions &&
        (pixels < minScrollExtent || pixels > maxScrollExtent)) {
      correctPixels(pixels.clamp(minScrollExtent, maxScrollExtent));
      return false;
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}
