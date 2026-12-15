import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/user_prompt.dart';
import 'package:anx_reader/service/ai/tools/saved_prompt_tool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('opt-in templates', () {
    final first = UserPrompt(
        id: 'x',
        name: 'Shared',
        content: 'shared instructions',
        order: 0,
        createdAt: DateTime.utc(2025),
        updatedAt: DateTime.utc(2025),
        allowTool: true);
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      Prefs().userPrompts = [
        first,
        first.copyWith(
            id: 'y',
            name: 'Private name',
            content: 'Private contents',
            allowTool: false),
        first.copyWith(id: 'z', name: 'Disabled', enabled: false)
      ];
    });
    test('only authorized names are sent until the correct tool call',
        () async {
      final tool = SavedPromptTool();
      expect(tool.tool.description, contains('Shared'));
      for (final hidden in ['Private', 'Disabled', 'shared instructions']) {
        expect(tool.tool.description, isNot(contains(hidden)));
      }
      expect(await tool.tool.invoke({'number': 1}),
          contains('shared instructions'));
      for (final n in [0, 2, '1', null]) {
        expect(() => tool.run({'number': n}), throwsStateError);
      }
    });
    test(
        'edits, revocation and disabling the tool take effect during a request',
        () {
      final tool = SavedPromptTool();
      for (final updated in [
        first.copyWith(content: 'changed'),
        first.copyWith(allowTool: false),
        first.copyWith(enabled: false)
      ]) {
        Prefs().userPrompts = [updated];
        expect(() => tool.run({'number': 1}), throwsStateError);
      }
      Prefs().userPrompts = [first];
      Prefs().enabledAiToolIds = [];
      expect(() => tool.run({'number': 1}), throwsStateError);
    });
  });
}
