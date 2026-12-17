import 'package:anx_reader/widgets/common/container/outlined_container.dart';
import 'package:flutter/material.dart';

class ToolTileBase extends StatefulWidget {
  const ToolTileBase({
    super.key,
    required this.title,
    required this.leadingIcon,
    this.subtitle,
    required this.statusColor,
    this.initiallyExpanded = false,
    this.contentBuilder,
  });

  final String title;
  final String? subtitle;
  final IconData leadingIcon;
  final Color statusColor;
  final bool initiallyExpanded;
  final WidgetBuilder? contentBuilder;

  bool get expandable => contentBuilder != null;

  static Color statusColorFor(BuildContext context, String status) {
    switch (status) {
      case 'success':
        return Theme.of(context).colorScheme.primary;
      case 'failed':
        return Theme.of(context).colorScheme.error;
      default:
        return Theme.of(context).colorScheme.tertiary;
    }
  }

  @override
  State<ToolTileBase> createState() => _ToolTileBaseState();
}

class _ToolTileBaseState extends State<ToolTileBase> {
  late bool _expanded;

  @override
  void initState() {
    super.initState();
    _expanded = widget.initiallyExpanded;
  }

  void _toggle() {
    if (!widget.expandable) {
      return;
    }
    setState(() {
      _expanded = !_expanded;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return OutlinedContainer(
      padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 12),
      radius: 14,
      child: InkWell(
        onTap: widget.expandable ? _toggle : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(widget.leadingIcon, size: 12),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    widget.title,
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: widget.statusColor,
                    shape: BoxShape.circle,
                  ),
                ),
              ],
            ),
            if (widget.subtitle case final subtitle?)
              Padding(
                padding: const EdgeInsets.only(left: 20, top: 2),
                child: Text(subtitle, style: theme.textTheme.bodySmall),
              ),
            if (widget.expandable && _expanded) ...[
              const SizedBox(height: 8),
              widget.contentBuilder!(context),
            ],
          ],
        ),
      ),
    );
  }
}
