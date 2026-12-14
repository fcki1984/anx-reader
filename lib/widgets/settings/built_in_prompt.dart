import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_prompts.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

List<SettingsTile> translationPromptTiles(L10n l10n) => <Map<String, dynamic>>[
      {
        "identifier": AiPrompts.translate,
        "title": l10n.settingsAiPromptTranslateAndDictionary,
        "variables": ["text", "to_locale", "from_locale", "contextText"],
      },
      {
        "identifier": AiPrompts.fullTextTranslate,
        "title": l10n.settingsAiPromptFullTextTranslate,
        "variables": ["text", "to_locale", "from_locale"],
      },
    ].map(builtInPromptTile).toList();

SettingsTile builtInPromptTile(Map<String, dynamic> prompt) {
  final promptIdentifier = prompt["identifier"] as AiPrompts;
  return SettingsTile.navigation(
    title: Text(prompt["title"]),
    onPressed: (context) {
      SmartDialog.show(builder: (context) {
        final controller = TextEditingController(
          text: Prefs().getAiPrompt(promptIdentifier),
        );

        return AlertDialog(
          title: Text(prompt["title"]),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                maxLines: 10,
                controller: controller,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                ),
              ),
              Wrap(
                children: [
                  for (var variable in prompt["variables"])
                    TextButton(
                      onPressed: () {
                        // insert the variables at the cursor
                        if (controller.selection.start == -1 ||
                            controller.selection.end == -1) {
                          return;
                        }

                        controller.text = controller.text.replaceRange(
                          controller.selection.start,
                          controller.selection.end,
                          '{{$variable}}',
                        );
                      },
                      child: Text(
                        '{{$variable}}',
                      ),
                    ),
                ],
              )
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                Prefs().deleteAiPrompt(promptIdentifier);
                controller.text = Prefs().getAiPrompt(promptIdentifier);
              },
              child: Text(L10n.of(context).commonReset),
            ),
            TextButton(
              onPressed: () {
                Prefs().saveAiPrompt(
                  promptIdentifier,
                  controller.text,
                );
                SmartDialog.dismiss();
                AnxToast.show(L10n.of(context).commonSaveSuccess);
              },
              child: Text(L10n.of(context).commonSave),
            ),
          ],
        );
      });
    },
  );
}
