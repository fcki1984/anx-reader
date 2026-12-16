import 'package:anx_reader/utils/anx_ui.dart';
import 'package:flutter/material.dart';

abstract class AbstractSettingsTile extends StatelessWidget {
  const AbstractSettingsTile({super.key});
}

enum SettingsTileType { simpleTile, switchTile, navigationTile }

class SettingsTile extends AbstractSettingsTile {
  SettingsTile({
    this.leading,
    this.trailing,
    this.value,
    required this.title,
    this.description,
    this.onPressed,
    this.enabled = true,
    super.key,
  }) {
    onToggle = null;
    initialValue = null;
    activeSwitchColor = null;
    tileType = SettingsTileType.simpleTile;
  }

  SettingsTile.navigation({
    this.leading,
    this.trailing,
    this.value,
    required this.title,
    this.description,
    this.onPressed,
    this.enabled = true,
    super.key,
  }) {
    onToggle = null;
    initialValue = null;
    activeSwitchColor = null;
    tileType = SettingsTileType.navigationTile;
  }

  SettingsTile.switchTile({
    required this.initialValue,
    required this.onToggle,
    this.activeSwitchColor,
    this.leading,
    this.trailing,
    required this.title,
    this.description,
    this.onPressed,
    this.enabled = true,
    super.key,
  }) {
    value = null;
    tileType = SettingsTileType.switchTile;
  }

  /// The widget at the beginning of the tile
  final Widget? leading;

  /// The Widget at the end of the tile
  final Widget? trailing;

  /// The widget at the center of the tile
  final Widget title;

  /// The widget at the bottom of the [title]
  final Widget? description;

  /// A function that is called by tap on a tile
  final Function(BuildContext context)? onPressed;

  late final Color? activeSwitchColor;
  late final Widget? value;
  late final Function(bool value)? onToggle;
  late final SettingsTileType tileType;
  late final bool? initialValue;
  late final bool enabled;

  @override
  Widget build(BuildContext context) {
    return AndroidSettingsTile(
      description: description,
      onPressed: onPressed,
      onToggle: onToggle,
      tileType: tileType,
      value: value,
      leading: leading,
      title: title,
      enabled: enabled,
      activeSwitchColor: activeSwitchColor,
      initialValue: initialValue ?? false,
      trailing: trailing,
    );
  }
}

class AndroidSettingsTile extends StatelessWidget {
  const AndroidSettingsTile({
    required this.tileType,
    required this.leading,
    required this.title,
    required this.description,
    required this.onPressed,
    required this.onToggle,
    required this.value,
    required this.initialValue,
    required this.activeSwitchColor,
    required this.enabled,
    required this.trailing,
    super.key,
  });

  final SettingsTileType tileType;
  final Widget? leading;
  final Widget? title;
  final Widget? description;
  final Function(BuildContext context)? onPressed;
  final Function(bool value)? onToggle;
  final Widget? value;
  final bool initialValue;
  final bool enabled;
  final Color? activeSwitchColor;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isSwitch = tileType == SettingsTileType.switchTile;
    final subtitle = value ?? description;
    final leadingColor = enabled ? colors.primary : theme.disabledColor;
    final muted = enabled ? colors.onSurfaceVariant : theme.disabledColor;
    return IgnorePointer(
      ignoring: !enabled,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: !enabled
              ? null
              : isSwitch && onToggle != null
                  ? () => onToggle!(!initialValue)
                  : onPressed == null
                      ? null
                      : () => onPressed!(context),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(16, 10, 12, 10),
              child: Row(children: [
                if (leading != null) ...[
                  IconTheme.merge(
                    data: IconThemeData(
                        color: leadingColor, size: AnxUi.toolbarIcon),
                    child: leading!,
                  ),
                  const SizedBox(width: 12),
                ],
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      DefaultTextStyle(
                        style: theme.textTheme.bodyLarge!.copyWith(
                          color:
                              enabled ? colors.onSurface : theme.disabledColor,
                        ),
                        child: title ?? const SizedBox.shrink(),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 4),
                        DefaultTextStyle(
                          style:
                              theme.textTheme.bodySmall!.copyWith(color: muted),
                          child: subtitle,
                        ),
                      ],
                    ],
                  ),
                ),
                if (trailing != null ||
                    isSwitch ||
                    tileType == SettingsTileType.navigationTile)
                  const SizedBox(width: 8),
                if (trailing != null)
                  IconTheme.merge(
                    data:
                        IconThemeData(size: AnxUi.auxiliaryIcon, color: muted),
                    child: trailing!,
                  ),
                if (isSwitch)
                  Switch(
                    value: initialValue,
                    onChanged: enabled ? onToggle : null,
                    activeThumbColor: activeSwitchColor,
                  )
                else if (tileType == SettingsTileType.navigationTile &&
                    trailing == null)
                  Icon(Icons.chevron_right,
                      size: AnxUi.auxiliaryIcon, color: muted),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

class CustomSettingsTile extends AbstractSettingsTile {
  const CustomSettingsTile({
    required this.child,
    super.key,
  });

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return child;
  }
}
