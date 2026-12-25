import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_base.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:heroine/heroine.dart';

class DashboardTileDetailView extends ConsumerStatefulWidget {
  const DashboardTileDetailView({
    super.key,
    required this.tile,
    required this.heroTag,
    this.animationValue = 1.0,
  });

  final StatisticsDashboardTileBase tile;
  final String heroTag;
  final double animationValue;

  @override
  ConsumerState<DashboardTileDetailView> createState() =>
      _DashboardTileDetailViewState();
}

class _DashboardTileDetailViewState
    extends ConsumerState<DashboardTileDetailView>
    with SingleTickerProviderStateMixin {
  final _offset = ValueNotifier(Offset.zero);
  Offset _from = Offset.zero;
  bool _cancelled = false;
  late final AnimationController _return = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
  )..addListener(() {
      _offset.value =
          _from * (1 - Curves.easeOutCubic.transform(_return.value));
    });

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context) && _return.isAnimating) {
      _return.value = 1;
    }
  }

  @override
  void dispose() {
    _return.dispose();
    _offset.dispose();
    super.dispose();
  }

  void _restore() {
    _from = _offset.value;
    if (_from == Offset.zero || MediaQuery.disableAnimationsOf(context)) {
      _offset.value = Offset.zero;
    } else {
      _return.forward(from: 0);
    }
  }

  void _handleDragEnd(DragEndDetails details) {
    final displacement = _offset.value;
    final velocity = details.velocity.pixelsPerSecond;
    final distance = displacement.distance;
    final outward = distance == 0
        ? 0.0
        : (velocity.dx * displacement.dx + velocity.dy * displacement.dy) /
            distance;
    if (!_cancelled && (outward > 500 || (distance > 100 && outward > -500))) {
      Navigator.of(context).pop();
    } else {
      _restore();
    }
  }

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    final face = widget.tile.buildFlipSide(context, ref);
    return ValueListenableBuilder<Offset>(
      valueListenable: _offset,
      child: Listener(
        // An accepted pan may end with onPanEnd even for a pointer cancel.
        onPointerCancel: (_) => _cancelled = true,
        child: GestureDetector(
          onPanDown: (_) {
            _cancelled = false;
            _return.stop();
          },
          onPanUpdate: (details) => _offset.value += details.delta,
          onPanEnd: _handleDragEnd,
          onPanCancel: _restore,
          child: reduced ? face : Heroine(tag: widget.heroTag, child: face),
        ),
      ),
      builder: (context, offset, child) => Stack(
        alignment: Alignment.center,
        children: [
          Positioned.fill(
            child: GestureDetector(
              onTap: () => Navigator.of(context).pop(),
              child: ColoredBox(
                color: Colors.black.withValues(
                  alpha: reduced
                      ? 0.4
                      : 0.4 *
                          widget.animationValue *
                          (1 - (offset.distance / 200).clamp(0, 1)),
                ),
              ),
            ),
          ),
          Transform.translate(offset: offset, child: child),
        ],
      ),
    );
  }
}
