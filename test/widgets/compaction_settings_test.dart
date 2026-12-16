import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/widgets/ai/chat_compaction_dialog.dart';
import 'package:anx_reader/widgets/ai/compaction_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const provider = AiProvider(
    id: 'existing',
    title: 'Gateway',
    url: 'https://proxy.test/v1/responses',
    protocol: AiProtocol.responses,
    apiKeys: [AiApiKey(id: 'k', key: 'fake')],
    model: 'alpha',
    models: ['alpha', 'beta'],
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().saveAiProviders([provider]);
    Prefs().selectedAiService = provider.id;
  });

  Future<void> open(WidgetTester tester, Widget content) async {
    await tester.binding.setSurfaceSize(const Size(340, 650));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: Scaffold(
          body: Builder(
              builder: (context) => TextButton(
                    onPressed: () => Navigator.push(context,
                        MaterialPageRoute<void>(builder: (_) => content)),
                    child: const Text('Open'),
                  ))),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  testWidgets(
      'settings validate both percentages and save an independent route',
      (tester) async {
    await open(tester, const CompactionSettingsPage());
    await tester.tap(find.byType(SwitchListTile).first);
    await tester.tap(find.text('Use the conversation model'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Gateway · beta').last);
    await tester.pumpAndSettle();
    final trigger = find.byType(TextFormField).first;
    await tester.enterText(trigger, '37');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(CompactionOptions.raw, isNull);
    await tester.enterText(trigger, '85');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final saved = CompactionOptions.read();
    expect(saved.enabled, isTrue);
    expect(saved.trigger, 85);
    expect(saved.release, 37.5);
    expect(saved.route?.model, 'beta');
    expect(saved.template, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'pause locally, inspect typed notes and clear without deleting originals',
      (tester) async {
    final chat = ConversationCompaction('one', provider, [
      for (var i = 0; i < 7; i++) ...[
        ChatMessage.humanText('Question $i'),
        ChatMessage.ai('字' * 200),
      ],
    ]);
    await chat.compact(
        current: () => true,
        request: (_) async =>
            '{"notes":[{"turn":1,"kind":"open","text":"Who returned?"}]}');
    await open(tester, ChatCompactionDialog(chat: chat, current: () => true));
    expect(find.textContaining('Who returned?'), findsOneWidget);
    final pause = find.byType(SwitchListTile);
    await tester.ensureVisible(pause);
    await tester.pumpAndSettle();
    await tester.tap(pause);
    await tester.pumpAndSettle();
    expect(chat.paused, isTrue);
    final clear = find.text('Clear notes and use original messages');
    await tester.ensureVisible(clear);
    await tester.pumpAndSettle();
    await tester.tap(clear);
    await tester.pumpAndSettle();
    expect(chat.paused, isTrue);
    expect(chat.hasSnapshot, isFalse);
    expect(chat.context, hasLength(14));
    expect(tester.takeException(), isNull);
  });
}
