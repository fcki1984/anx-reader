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
