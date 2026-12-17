import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';

/// Drag the grip without stealing scroll gestures from the conversation.
class ReaderPanel extends StatefulWidget {
  const ReaderPanel(
      {super.key,
      required this.child,
      this.initial = .48,
      this.minimumHeight = 340,
      this.avoidKeyboard = true});
  final Widget child;
  final double initial;
  final double minimumHeight;
  final bool avoidKeyboard;

  @override
  State<ReaderPanel> createState() => _ReaderPanelState();
}

class _ReaderPanelState extends State<ReaderPanel> {
  late double fraction = widget.initial;

  @override
  Widget build(BuildContext context) {
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    final l = L10n.of(context);
    return Padding(
      padding: EdgeInsets.only(bottom: widget.avoidKeyboard ? inset : 0),
      child: SafeArea(
          top: false,
          child: LayoutBuilder(builder: (context, constraints) {
            final max = constraints.maxHeight;
            final min = widget.minimumHeight.clamp(0.0, max);
            final height = widget.avoidKeyboard
                ? (inset > 0 ? max : max * fraction).clamp(min, max)
                : ((max * fraction).clamp(min, max) + inset).clamp(min, max);
            final expanded = fraction >= .85;
            void toggle() =>
                setState(() => fraction = expanded ? widget.initial : .96);
            return SizedBox(
                height: height,
                child: Column(children: [
                  if (max > min && inset == 0)
                    Semantics(
                        button: true,
                        label: expanded
                            ? l.readerPanelShrink
                            : l.readerPanelExpand,
                        child: GestureDetector(
                            key: const ValueKey('reader-panel-grip'),
                            behavior: HitTestBehavior.opaque,
                            onTap: toggle,
                            onVerticalDragUpdate: (event) => setState(() =>
                                fraction = (height / max - event.delta.dy / max)
                                    .clamp(.32, 1.0)),
                            child: SizedBox(
                                width: double.infinity,
                                height: 28,
                                child: Center(
                                    child: Container(
                                        width: 42,
                                        height: 4,
                                        decoration: BoxDecoration(
                                            color: Theme.of(context)
                                                .colorScheme
                                                .outlineVariant,
                                            borderRadius: BorderRadius.circular(4))))))),
                  // Chat owns its keyboard inset. Keep its painted content
                  // separate from the moving sheet and drag handle.
                  Expanded(
                      child: widget.avoidKeyboard
                          ? widget.child
                          : RepaintBoundary(child: widget.child))
                ]));
          })),
    );
  }
}
