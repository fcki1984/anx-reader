import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/providers/tts_providers.dart';
import 'package:anx_reader/service/config/config_item.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/widgets/settings/service_config_form.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final tts in [true, false]) {
    testWidgets(
        'service edit, switch and reopen (${tts ? 'TTS' : 'translation'})',
        (t) async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      const initial = {'url': 'abcde', 'key': 'secret', 'port': 80};
      const service = 'example';
      const translator = TranslateService.deepl;
      if (tts) {
        await Prefs().saveOnlineTtsConfig(service, initial);
      } else {
        Prefs().saveTranslateServiceConfig(translator, initial);
      }
      Map<String, dynamic> draft = {};
      Widget form({bool other = false}) => ProviderScope(child: MaterialApp(
              home: Scaffold(body: Consumer(builder: (context, ref, _) {
            final config = other
                ? {'url': 'other'}
                : tts
                    ? ref.watch(onlineTtsConfigProvider(service))
                    : Prefs().getTranslateServiceConfig(translator)!;
            return ServiceConfigForm(
                key: ValueKey(other),
                configItems: [
                  ConfigItem(
                      key: 'url', label: 'URL', type: ConfigItemType.text),
                  ConfigItem(
                      key: 'key', label: 'Key', type: ConfigItemType.password),
                  ConfigItem(
                      key: 'port', label: 'Port', type: ConfigItemType.number),
                ],
                initialConfig: config,
                onConfigChanged: (change) {
                  draft = change;
                  if (tts) {
                    for (final field in change.entries) {
                      if (config[field.key] != field.value) {
                        ref
                            .read(onlineTtsConfigProvider(service).notifier)
                            .updateConfig(field.key, field.value);
                      }
                    }
                  }
                });
          }))));
      await t.pumpWidget(form());
      final fields = find.byType(TextField);
      TextEditingValue value(int i) =>
          t.widget<TextField>(fields.at(i)).controller!.value;
      Future<void> type(int i, String text, int caret,
          {TextRange composing = TextRange.empty}) async {
        await t.showKeyboard(fields.at(i));
        final next = TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: caret),
            composing: composing);
        t.testTextInput.updateEditingValue(next);
        await t.pump();
        expect(value(i), next);
      }

      await type(0, 'abXcde', 3, composing: const TextRange(start: 2, end: 3));
      await type(0, 'abXYcde', 4, composing: const TextRange(start: 2, end: 4));
      await type(0, 'abpastecde', 7);
      await type(0, 'abpasteZcde', 8);
      await type(1, 'secXret', 4);
      await t.tap(find.byIcon(Icons.visibility));
      await t.pump();
      expect(value(1).selection.baseOffset, 4);
      await type(2, '', 0);
      await type(2, '443', 3);
      if (!tts) Prefs().saveTranslateServiceConfig(translator, draft);
      await t.pumpWidget(form(other: true));
      expect(value(0).text, 'other');
      expect(value(1).text, isEmpty);
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(form());
      expect([for (var i = 0; i < 3; i++) value(i).text],
          ['abpasteZcde', 'secXret', '443']);
      expect(t.widget<TextField>(fields.at(1)).obscureText, isTrue);
    });
  }
}
