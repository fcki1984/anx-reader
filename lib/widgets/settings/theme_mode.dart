import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/theme_mode_to_string.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

class ChangeThemeMode extends StatelessWidget {
  const ChangeThemeMode({super.key});

  @override
  Widget build(BuildContext context) {
    final prefs = context.watch<Prefs>();
    final t = L10n.of(context);
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      children: [
        for (final (mode, label, icon) in [
          ('auto', t.settingsSystemMode, Icons.brightness_auto_outlined),
          ('dark', t.settingsDarkMode, Icons.dark_mode_outlined),
          ('light', t.settingsLightMode, Icons.light_mode_outlined),
        ])
          ChoiceChip(
            selected: themeModeToString(prefs.themeMode) == mode,
            avatar: Icon(icon, size: 18),
            label: Text(label),
            onSelected: (_) => prefs.saveThemeModeToPrefs(mode),
          ),
      ],
    );
  }
}
