import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/tts/tts_service.dart' as tts;
import 'package:anx_reader/providers/tts_providers.dart';
import 'package:anx_reader/service/config/config_item.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/widgets/settings/service_config_form.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final service in ['openai', 'azure', 'deepl', 'aliyun']) {
    testWidgets('changing $service destination clears credentials atomically',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      final translation = service == 'deepl';
      final speech = tts.getTtsService(service).provider;
      final deepl = TranslateService.deepl.provider;
      final config = translation ? deepl.getConfig() : speech.getConfig();
      final changes = <Map<String, dynamic>>[];
      final credentials = <String>[];
      await tester.pumpWidget(MaterialApp(
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: Scaffold(
            body: SingleChildScrollView(child: Builder(builder: (context) {
          final fields = translation
              ? deepl.getConfigItems(context)
              : speech.getConfigItems(context);
          for (final item
              in fields.where((i) => i.type == ConfigItemType.password)) {
            config[item.key] = 'old-key';
            credentials.add(item.key);
          }
          return ServiceConfigForm(
            configItems: fields,
            initialConfig: config,
            addressField: service == 'azure'
                ? 'region'
                : translation
                    ? 'api_url'
                    : 'url',
            onConfigChanged: changes.add,
          );
        }))),
      ));
      await tester.pumpAndSettle();
      if (service == 'aliyun') {
        final dropdown = find.byType(DropdownButtonFormField<String>);
        await tester.ensureVisible(dropdown);
        await tester.tap(dropdown);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Shanghai').last);
      } else {
        final address = service == 'azure'
            ? 'region'
            : translation
                ? 'api_url'
                : 'url';
        final field = find.descendant(
            of: find.byKey(ValueKey(address)),
            matching: find.byType(TextField));
        await tester.enterText(
            field, service == 'azure' ? 'eastus' : 'https://other.test');
      }
      await tester.pumpAndSettle();
      expect(changes, hasLength(1));
      expect(credentials.toSet(), hasLength(service == 'aliyun' ? 3 : 1));
      for (final field in credentials) {
        expect(changes.single[field], isEmpty);
        final input = tester.widget<TextField>(find.descendant(
            of: find.byKey(ValueKey(field)), matching: find.byType(TextField)));
        expect(input.controller!.text, isEmpty);
        expect(input.obscureText, isTrue);
      }
    });
  }

  testWidgets('a synced address cannot inherit a key from an unsaved draft',
      (tester) async {
    final changes = <Map<String, dynamic>>[];
    Widget form(String url) => MaterialApp(
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: Scaffold(
            body: ServiceConfigForm(
          configItems: [
            ConfigItem(key: 'url', label: 'URL', type: ConfigItemType.text),
            ConfigItem(key: 'key', label: 'Key', type: ConfigItemType.password),
            ConfigItem(key: 'model', label: 'Model', type: ConfigItemType.text),
          ],
          initialConfig: {'url': url, 'key': ''},
          onConfigChanged: changes.add,
          addressField: 'url',
        )));
    await tester.pumpWidget(form('https://first.example'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(1), 'draft-key');
    await tester.pumpWidget(form('https://second.example'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'model');
    expect(changes.last['url'], 'https://second.example');
    expect(changes.last['key'], isEmpty);
  });

  testWidgets('service errors cannot display a response or credentials',
      (tester) async {
    final provider = TranslateService.deepl.provider;
    await tester.pumpWidget(MaterialApp(
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: Scaffold(
            body: provider.convertStreamToWidget(
          Stream<String>.fromFuture(Future<String>.delayed(
              const Duration(milliseconds: 100),
              () => throw Exception('secret-key'))),
        ))));
    await tester.pumpAndSettle();
    expect(find.textContaining('secret-key'), findsNothing);
    expect(
        find.textContaining('Check your translation service.'), findsOneWidget);
  });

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
