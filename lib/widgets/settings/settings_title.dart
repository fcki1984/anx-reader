import 'package:anx_reader/utils/anx_ui.dart';
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_route.dart';
import 'package:flutter/material.dart';

Widget settingsTitle({
  required BuildContext context,
  FocusNode? focusNode,
  required Icon icon,
  required String title,
  required bool isMobile,
  required int id,
  required int selectedIndex,
  required Function setDetail,
  required Widget subPage,
  required List<String> subtitle,
}) {
  if (!isMobile && Theme.of(context).platform == TargetPlatform.windows) {
    return Tooltip(
      message: subtitle.join(' • '),
      child: ListTile(
        focusNode: focusNode,
        leading: icon,
        title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
        selected: selectedIndex == id,
        selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        onTap: () => setDetail(subPage, id),
      ),
    );
  }
  return ListTile(
    leading: icon,
    title: Text(title),
    trailing: const Icon(Icons.chevron_right, size: AnxUi.auxiliaryIcon),
    selected: !isMobile && selectedIndex == id,
    subtitle: Text(subtitle.join(' • ')),
    onTap: () {
      if (!isMobile) {
        setDetail(subPage, id);
        return;
      }
      Navigator.push(
        context,
        settingsRoute(subPage, context: context),
      );
    },
  );
}

Widget settingsSections({
  required List<AbstractSettingsSection> sections,
}) {
  // return SettingsList(sections: sections);
  return ListView.builder(
    itemCount: sections.length,
    itemBuilder: (context, index) {
      return sections[index];
    },
  );
}
