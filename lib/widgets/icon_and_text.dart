import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:flutter/material.dart';

class IconAndText extends StatelessWidget {
  final Widget icon;
  final String text;
  final VoidCallback? onTap;
  final double? fontSize;
  final bool compact;

  const IconAndText({
    super.key,
    required this.icon,
    required this.text,
    this.onTap,
    this.fontSize,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    const width = kMinInteractiveDimension;
    final double height = compact ? 50 : 60;

    if (!Prefs().showActionLabels) {
      if (onTap == null) {
        return SizedBox(
          width: width,
          height: height,
          child: Semantics(label: text, child: Center(child: icon)),
        );
      }

      return Tooltip(
        message: text,
        excludeFromSemantics: true,
        child: IconButton(
          onPressed: onTap,
          padding: const EdgeInsets.all(8),
          icon: Semantics(label: text, child: icon),
        ),
      );
    }

    Widget content = SizedBox(
      width: width,
      height: height,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          icon,
          SizedBox(height: compact ? 2 : 4),
          Flexible(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Container(
                constraints: BoxConstraints(maxWidth: compact ? 72 : 96),
                child: Text(
                  text,
                  style: Theme.of(context)
                      .textTheme
                      .labelLarge
                      ?.copyWith(fontSize: fontSize),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ),
        ],
      ),
    );

    if (onTap == null) {
      return content;
    }

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: content,
      ),
    );
  }
}
