import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Keep the tapped note at its screen position if new rows arrive above it
/// while the reader is open. The ordinary ListView still owns scrolling,
/// padding, page storage, keyboard dismissal and the platform's physics.
class NoteListView extends ListView {
  NoteListView.builder({
    super.key,
    super.controller,
    super.padding,
    super.keyboardDismissBehavior,
    required super.itemCount,
    required super.itemBuilder,
    required super.findChildIndexCallback,
  }) : super.builder();

  static void remember(BuildContext context) {
    final list = context.findAncestorRenderObjectOfType<_NoteRenderList>();
    if (list == null) return;
    final row = context.findRenderObject();
    if (row is RenderBox) list.remember(row);
  }

  @override
  Widget buildChildLayout(BuildContext context) =>
      _NoteSliver(delegate: childrenDelegate);
}

class _NoteSliver extends SliverList {
  const _NoteSliver({required super.delegate});

  @override
  RenderSliverList createRenderObject(BuildContext context) =>
      _NoteRenderList(childManager: context as SliverMultiBoxAdaptorElement);
}

class _NoteRenderList extends RenderSliverList {
  _NoteRenderList({required super.childManager});

  RenderBox? _anchor;
  double _scroll = 0;
  double _top = 0;

  void remember(RenderBox row) {
    // Only the sliver's own child has a layout offset. Reading paint
    // transforms deeper in the tile during layout can require its size.
    RenderObject child = row;
    while (child.parent != this) {
      final parent = child.parent;
      if (parent == null) return;
      child = parent;
    }
    if (child is! RenderBox) return;
    _anchor = child;
    _scroll = constraints.scrollOffset;
    _top = childScrollOffset(child)!;
  }

  @override
  void performLayout() {
    super.performLayout();
    final row = _anchor;
    if (row == null) return;
    // A drag, a different filter, or deletion of the note takes precedence.
    if (!row.attached || constraints.scrollOffset != _scroll) {
      _anchor = null;
      return;
    }
    if (geometry!.scrollOffsetCorrection != null) return;
    final delta = (childScrollOffset(row) ?? _top) - _top;
    if (!delta.isFinite || delta.abs() < .01) return;
    _anchor = null;
    // Correct before painting, never jump back from a post-frame callback.
    final correction = delta < -_scroll ? -_scroll : delta;
    if (correction != 0) {
      geometry = SliverGeometry(scrollOffsetCorrection: correction);
    }
  }
}
