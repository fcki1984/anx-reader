import 'dart:math' as math;

import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// The list grows upwards. A pixel offset alone drifts as its last reply
/// grows, or when the keyboard changes the height available for messages.
class ChatScrollAnchor {
  double offset = 0;
  double? tailHeight;
  double? viewport;
}

class ChatScrollController extends ScrollController {
  ChatScrollController() : super(keepScrollOffset: false);
  ChatScrollAnchor anchor = ChatScrollAnchor();

  ChatScrollAnchor save() {
    // Two switches can arrive before the list has even been rebuilt.
    if (hasClients && (position as _ChatPosition).anchor == anchor) {
      anchor.offset = offset;
    }
    return anchor;
  }

  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics,
          ScrollContext context, ScrollPosition? oldPosition) =>
      _ChatPosition(
          physics: physics,
          context: context,
          anchor: anchor,
          oldPosition: oldPosition);
}

class _ChatPosition extends ScrollPositionWithSingleContext {
  _ChatPosition(
      {required super.physics,
      required super.context,
      required this.anchor,
      super.oldPosition})
      : _height = anchor.tailHeight,
        super(initialPixels: anchor.offset, keepScrollOffset: false);
  final ChatScrollAnchor anchor;
  double? _height;

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final tail = anchor.tailHeight;
    final growth = tail == null || _height == null ? 0.0 : tail - _height!;
    _height = tail;
    final shrink = (anchor.viewport ?? viewportDimension) - viewportDimension;
    anchor.viewport = viewportDimension;
    // At zero, follow the newest text. Otherwise correct within this layout,
    // before paint, without cancelling a drag or starting a new animation.
    if (pixels > 0 && (growth + shrink).abs() > precisionErrorTolerance) {
      final target =
          (pixels + growth + shrink).clamp(minScrollExtent, maxScrollExtent);
      if (target != pixels) {
        correctBy(target - pixels);
        return false;
      }
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}

/// Estimated list extents fluctuate as cards of different heights enter the
/// cache. Measure only the actual newest row, leaving old rows lazy.
class ChatTail extends SingleChildRenderObjectWidget {
  const ChatTail({super.key, required this.anchor, required super.child});
  final ChatScrollAnchor anchor;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderTail(anchor);
  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderTail).anchor = anchor;
  }
}

class _RenderTail extends RenderProxyBox {
  _RenderTail(this.anchor);
  ChatScrollAnchor anchor;
  @override
  void performLayout() {
    super.performLayout();
    anchor.tailHeight = size.height;
  }
}

/// Keeps the chat composer reachable inside a short split pane without wrapping
/// its rounded container in extra desktop scrollbar or viewport repaint
/// boundaries when it already fits.
class ComposerScrollView extends StatelessWidget {
  const ComposerScrollView({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final inherited = ScrollConfiguration.of(context);
    return ScrollConfiguration(
      behavior: inherited.copyWith(scrollbars: false, overscroll: false),
      child: Scrollable(
        axisDirection: AxisDirection.up,
        viewportBuilder: (context, offset) => _ComposerViewport(
          offset: offset,
          child: ScrollConfiguration(behavior: inherited, child: child),
        ),
      ),
    );
  }
}

class _ComposerViewport extends SingleChildRenderObjectWidget {
  const _ComposerViewport({required this.offset, super.child});

  final ViewportOffset offset;

  @override
  _RenderComposerViewport createRenderObject(BuildContext context) =>
      _RenderComposerViewport(offset: offset);

  @override
  void updateRenderObject(
      BuildContext context, _RenderComposerViewport renderObject) {
    renderObject.offset = offset;
  }

  @override
  SingleChildRenderObjectElement createElement() =>
      _ComposerViewportElement(this);
}

class _ComposerViewportElement extends SingleChildRenderObjectElement
    with NotifiableElementMixin, ViewportElementMixin {
  _ComposerViewportElement(_ComposerViewport super.widget);
}

class _RenderComposerViewport extends RenderBox
    with RenderObjectWithChildMixin<RenderBox>
    implements RenderAbstractViewport {
  _RenderComposerViewport({required ViewportOffset offset}) : _offset = offset;

  ViewportOffset _offset;
  ViewportOffset get offset => _offset;
  set offset(ViewportOffset value) {
    if (value == _offset) return;
    if (attached) _offset.removeListener(_hasScrolled);
    _offset = value;
    if (attached) _offset.addListener(_hasScrolled);
    markNeedsLayout();
  }

  final LayerHandle<ClipRectLayer> _clipRectLayer =
      LayerHandle<ClipRectLayer>();

  void _hasScrolled() {
    markNeedsPaint();
    markNeedsSemanticsUpdate();
  }

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! ParentData) {
      child.parentData = ParentData();
    }
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _offset.addListener(_hasScrolled);
  }

  @override
  void detach() {
    _offset.removeListener(_hasScrolled);
    super.detach();
  }

  @override
  void dispose() {
    _clipRectLayer.layer = null;
    super.dispose();
  }

  @override
  bool get isRepaintBoundary => false;

  double get _maxScrollExtent {
    assert(hasSize);
    if (child == null) return 0.0;
    return math.max(0.0, child!.size.height - size.height);
  }

  Offset get _paintOffset =>
      child == null ? Offset.zero : _paintOffsetForPosition(offset.pixels);

  Offset _paintOffsetForPosition(double position) =>
      Offset(0.0, position - child!.size.height + size.height);

  bool _shouldClipAtPaintOffset(Offset paintOffset) =>
      paintOffset.dy < 0 || paintOffset.dy + child!.size.height > size.height;

  @override
  double computeMinIntrinsicWidth(double height) =>
      child?.getMinIntrinsicWidth(height) ?? 0.0;

  @override
  double computeMaxIntrinsicWidth(double height) =>
      child?.getMaxIntrinsicWidth(height) ?? 0.0;

  @override
  double computeMinIntrinsicHeight(double width) =>
      child?.getMinIntrinsicHeight(width) ?? 0.0;

  @override
  double computeMaxIntrinsicHeight(double width) =>
      child?.getMaxIntrinsicHeight(width) ?? 0.0;

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    if (child == null) return constraints.smallest;
    return constraints.constrain(
        child!.getDryLayout(constraints.widthConstraints()));
  }

  @override
  void performLayout() {
    if (child == null) {
      size = constraints.smallest;
    } else {
      child!.layout(constraints.widthConstraints(), parentUsesSize: true);
      size = constraints.constrain(child!.size);
    }
    final maxExtent = _maxScrollExtent;
    if (offset.hasPixels) {
      if (offset.pixels > maxExtent) {
        offset.correctBy(maxExtent - offset.pixels);
      } else if (offset.pixels < 0.0) {
        offset.correctBy(-offset.pixels);
      }
    }
    offset.applyViewportDimension(size.height);
    offset.applyContentDimensions(0.0, maxExtent);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null) {
      _clipRectLayer.layer = null;
      return;
    }
    final paintOffset = _paintOffset;
    void paintContents(PaintingContext context, Offset offset) {
      context.paintChild(child!, offset + paintOffset);
    }

    if (_shouldClipAtPaintOffset(paintOffset)) {
      _clipRectLayer.layer = context.pushClipRect(
        needsCompositing,
        offset,
        Offset.zero & size,
        paintContents,
        clipBehavior: Clip.hardEdge,
        oldLayer: _clipRectLayer.layer,
      );
    } else {
      _clipRectLayer.layer = null;
      paintContents(context, offset);
    }
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final paintOffset = _paintOffset;
    transform.translateByDouble(paintOffset.dx, paintOffset.dy, 0, 1);
  }

  @override
  Rect? describeApproximatePaintClip(RenderObject? child) {
    if (child != null && _shouldClipAtPaintOffset(_paintOffset)) {
      return Offset.zero & size;
    }
    return null;
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    if (child == null) return false;
    return result.addWithPaintOffset(
      offset: _paintOffset,
      position: position,
      hitTest: (BoxHitTestResult result, Offset transformed) =>
          child!.hitTest(result, position: transformed),
    );
  }

  @override
  RevealedOffset getOffsetToReveal(
    RenderObject target,
    double alignment, {
    Rect? rect,
    Axis? axis,
  }) {
    rect ??= target.paintBounds;
    if (target is! RenderBox || child == null) {
      return RevealedOffset(offset: offset.pixels, rect: rect);
    }
    final transform = target.getTransformTo(child);
    final bounds = MatrixUtils.transformRect(transform, rect);
    final leading = child!.size.height - bounds.bottom;
    final targetOffset = leading - (size.height - bounds.height) * alignment;
    return RevealedOffset(
      offset: targetOffset,
      rect: bounds.shift(_paintOffsetForPosition(targetOffset)),
    );
  }

  @override
  void showOnScreen({
    RenderObject? descendant,
    Rect? rect,
    Duration duration = Duration.zero,
    Curve curve = Curves.ease,
  }) {
    if (!offset.allowImplicitScrolling) {
      return super.showOnScreen(
        descendant: descendant,
        rect: rect,
        duration: duration,
        curve: curve,
      );
    }
    final newRect = RenderViewportBase.showInViewport(
      descendant: descendant,
      viewport: this,
      offset: offset,
      rect: rect,
      duration: duration,
      curve: curve,
    );
    super.showOnScreen(rect: newRect, duration: duration, curve: curve);
  }

  @override
  Rect describeSemanticsClip(RenderObject child) {
    final remaining = _maxScrollExtent - offset.pixels;
    return Rect.fromLTRB(
      semanticBounds.left,
      semanticBounds.top - remaining,
      semanticBounds.right,
      semanticBounds.bottom + offset.pixels,
    );
  }
}
