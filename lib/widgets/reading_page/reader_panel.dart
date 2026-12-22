import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';

/// The keyboard moves the composer, never the top of an expanded panel.
/// Chat's Scaffold consumes its own insets. Other panels consume them here.
class ReaderPanel extends StatefulWidget {
  const ReaderPanel({
    super.key,
    required this.child,
    this.initial = .48,
    this.minimumHeight = 340,
    this.startExpanded = false,
    this.avoidKeyboard = true,
  });

  final Widget child;
  final double initial;
  final double minimumHeight;
  final bool startExpanded;
  final bool avoidKeyboard;

  @override
  State<ReaderPanel> createState() => _ReaderPanelState();
}

class _ReaderPanelState extends State<ReaderPanel> {
  late double fraction = widget.startExpanded ? 1 : widget.initial;
  bool _keyboard = false;
  bool _dragging = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final showing = MediaQuery.viewInsetsOf(context).bottom > 0;
    if (showing && !_keyboard) fraction = 1;
    _keyboard = showing;
  }

  @override
  Widget build(BuildContext context) {
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    final bottom = MediaQuery.viewPaddingOf(context).bottom;
    final l = L10n.of(context);
    return LayoutBuilder(builder: (context, constraints) {
      final max = constraints.maxHeight;
      final min = widget.minimumHeight.clamp(0.0, max);
      final height = (max * fraction).clamp(min, max);
      final expanded = fraction >= .85;
      final duration = _dragging || MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 170);

      void toggle() {
        if (expanded) FocusScope.of(context).unfocus();
        setState(() => fraction = expanded ? widget.initial : 1);
      }

      return AnimatedContainer(
        duration: duration,
        curve: Curves.easeOutCubic,
        height: height,
        child: Column(children: [
          if (max > min)
            Semantics(
              button: true,
              label: expanded ? l.readerPanelShrink : l.readerPanelExpand,
              child: GestureDetector(
                key: const ValueKey('reader-panel-grip'),
                behavior: HitTestBehavior.opaque,
                onTap: toggle,
                onVerticalDragStart: (_) {
                  FocusScope.of(context).unfocus();
                  setState(() => _dragging = true);
                },
                onVerticalDragUpdate: (event) => setState(() => fraction =
                    ((max * fraction).clamp(min, max) - event.delta.dy)
                            .clamp(min, max) /
                        max),
                onVerticalDragEnd: (_) => setState(() => _dragging = false),
                onVerticalDragCancel: () => setState(() => _dragging = false),
                child: SizedBox(
                  width: double.infinity,
                  height: 28,
                  child: Center(
                      child: Container(
                    width: 42,
                    height: 4,
                    decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.outlineVariant,
                        borderRadius: BorderRadius.circular(4)),
                  )),
                ),
              ),
            ),
          Expanded(
              child: Padding(
            padding: EdgeInsets.only(
                bottom: widget.avoidKeyboard
                    ? (inset > bottom ? inset : bottom)
                    : MediaQuery.paddingOf(context).bottom),
            child: RepaintBoundary(child: widget.child),
          )),
        ]),
      );
    });
  }
}
