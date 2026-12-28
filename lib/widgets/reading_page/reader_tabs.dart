import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// PageController owns both taps and swipes. A new tap replaces the current
/// scroll activity at the visible offset, including a tap on the original tab.
class ReaderTabs extends StatefulWidget {
  const ReaderTabs({
    super.key,
    required this.tabs,
    required this.children,
    this.initialIndex = 0,
    this.selectionToken,
    this.maxPageHeight,
  });

  final List<Tab> tabs;
  final List<Widget> children;
  final int initialIndex;

  /// Changing this token reselects [initialIndex], including during a swipe.
  /// Ordinary reader progress updates leave the user's current tab alone.
  final Object? selectionToken;
  final double? maxPageHeight;

  @override
  State<ReaderTabs> createState() => _ReaderTabsState();
}

class _ReaderTabsState extends State<ReaderTabs>
    with SingleTickerProviderStateMixin {
  late final _pages = PageController(initialPage: widget.initialIndex)
    ..addListener(_sync);
  late final _tabs = TabController(
    length: widget.tabs.length,
    vsync: this,
    initialIndex: widget.initialIndex,
    animationDuration: Duration.zero,
  );
  final _heights = <int, double>{};
  late double _page = widget.initialIndex.toDouble();
  ScrollableState? _movingList;

  bool _onScrollStart(ScrollStartNotification event) {
    if (event.depth == 1 && event.metrics.axis == Axis.vertical) {
      _movingList = Scrollable.maybeOf(event.context!, axis: Axis.vertical);
    } else if (event.depth == 0 && event.metrics.axis == Axis.horizontal) {
      // A horizontal swipe starts inside the list and already holds it. A
      // tab tap starts outside it, so stop the outgoing fling at this frame.
      final list = _movingList;
      _movingList = null;
      if (list != null &&
          list.mounted &&
          list.position.isScrollingNotifier.value) {
        list.position.jumpTo(list.position.pixels);
      }
    }
    return false;
  }

  @override
  void didUpdateWidget(covariant ReaderTabs oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectionToken != oldWidget.selectionToken) {
      _select(widget.initialIndex);
    }
  }

  void _sync() {
    if (!_pages.hasClients || _pages.page == null || widget.tabs.isEmpty) {
      return;
    }
    final page = _pages.page!.clamp(0.0, (widget.tabs.length - 1).toDouble());
    _tabs.index = page.round();
    _tabs.offset = page - _tabs.index;
    if (_page != page && widget.maxPageHeight != null) {
      setState(() => _page = page);
    }
  }

  void _select(int index) {
    if (MediaQuery.disableAnimationsOf(context)) {
      _pages.jumpToPage(index);
    } else {
      _pages.animateToPage(index,
          duration: const Duration(milliseconds: 230),
          curve: Curves.easeOutCubic);
    }
    _sync();
  }

  @override
  void dispose() {
    _pages.dispose();
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final max = widget.maxPageHeight;
    double height(int i) => (_heights[i] ?? max!).clamp(0, max!);
    final lower = _page.floor();
    final upper = _page.ceil();
    final view = PageView(
      controller: _pages,
      children: max == null
          ? widget.children
          : [
              for (final (i, child) in widget.children.indexed)
                SingleChildScrollView(
                  key: PageStorageKey(i),
                  primary: false,
                  child: _MeasureHeight(
                    onHeight: (value) {
                      if (mounted && _heights[i] != value) {
                        setState(() => _heights[i] = value);
                      }
                    },
                    child: child,
                  ),
                ),
            ],
    );
    return Column(mainAxisSize: MainAxisSize.min, children: [
      TabBar(controller: _tabs, tabs: widget.tabs, onTap: _select),
      if (max == null)
        Expanded(
            child: Padding(
                padding: const EdgeInsets.all(16),
                child: NotificationListener<ScrollStartNotification>(
                  onNotification: _onScrollStart,
                  child: view,
                )))
      else ...[
        const Divider(height: 0),
        Flexible(
            child: SizedBox(
          height:
              height(lower) + (height(upper) - height(lower)) * (_page - lower),
          child: view,
        )),
      ]
    ]);
  }
}

class _MeasureHeight extends SingleChildRenderObjectWidget {
  const _MeasureHeight({required this.onHeight, required super.child});
  final ValueChanged<double> onHeight;

  @override
  _HeightReporter createRenderObject(BuildContext context) =>
      _HeightReporter(onHeight);

  @override
  void updateRenderObject(
      BuildContext context, covariant _HeightReporter renderObject) {
    renderObject.onHeight = onHeight;
  }
}

class _HeightReporter extends RenderProxyBox {
  _HeightReporter(this.onHeight);
  ValueChanged<double> onHeight;
  double? _height;

  @override
  void performLayout() {
    super.performLayout();
    if (_height == size.height) return;
    _height = size.height;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (attached) onHeight(size.height);
    });
  }
}
