import 'dart:async';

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

  testWidgets('session limits, small-window warning and live advanced defaults',
      (tester) async {
    final session = provider.copyWith(
        model: 'session-model', modelContextLimits: {'session-model': 8192});
    await open(tester, CompactionSettingsPage(chat: session));
    expect(
        find.textContaining(
            'session-model · Window of 8192 tokens. Start at 7373 and aim for 3072'),
        findsOneWidget);
    expect(find.textContaining('The trigger exceeds the input budget'),
        findsOneWidget);
    expect(find.textContaining('Up to 6144 tokens'), findsOneWidget);
    expect(find.textContaining('2048 tokens of output'), findsOneWidget);
    expect(find.textContaining('At most 8 turns per batch.'), findsOneWidget);
    expect(find.textContaining('Wait up to 600 seconds'), findsOneWidget);
    final l = L10n.of(tester.element(find.byType(CompactionSettingsPage)));
    expect(find.text(l.compactLimitsHint(1, 600)), findsOneWidget);
    expect(find.text('Timeout per request (seconds)'), findsNothing);
    final trigger = find.byType(TextFormField).first;
    await tester.ensureVisible(trigger);
    await tester.enterText(trigger, '70');
    await tester.pumpAndSettle();
    expect(
        find.textContaining('Start at 5735 and aim for 3072'), findsOneWidget);
    expect(find.textContaining('The trigger exceeds the input budget'),
        findsNothing);
    final advanced = find.text('Advanced settings');
    await tester.ensureVisible(advanced);
    await tester.pumpAndSettle();
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    final numbers = find.byType(TextFormField);
    for (final (index, value) in [
      (2, '4'),
      (3, '250'),
      (4, '1234'),
      (7, '30'),
      (8, '2')
    ]) {
      await tester.ensureVisible(numbers.at(index));
      await tester.enterText(numbers.at(index), value);
      await tester.pumpAndSettle();
    }
    expect(
        find.textContaining('1234 tokens of material and 250 tokens of output'),
        findsOneWidget);
    expect(find.textContaining('Wait up to 30 seconds'), findsOneWidget);
    expect(find.text(l.compactLimitsHint(2, 30)), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final config = CompactionOptions.read();
    expect(config.recent, 4);
    expect(config.timeout, 30);
    expect(config.concurrency, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('correction first, clear warning and source of current recall',
      (tester) async {
    await const CompactionOptions(recall: true, recent: 1).save();
    final messages = [
      for (var i = 1; i <= 3; i++) ...[
        ChatMessage.humanText(
            i == 1 ? 'Who left the greenhouse?' : 'Question $i'),
        ChatMessage.ai('<think>private</think>${'字' * 200}'),
      ],
    ];
    final chat = ConversationCompaction('one', provider, messages);
    expect(
        await chat.compact(
            current: () => true,
            request: (_) async =>
                '{"notes":[{"turn":1,"kind":"reader","text":"Earlier view"},'
                '{"turn":2,"kind":"correction","text":"Correction first"}]}'),
        isTrue);
    final question = ChatMessage.humanText('greenhouse');
    chat.trackRecall([...chat.contextFor('greenhouse'), question], overhead: 0);
    final next = ConversationCompaction('one', provider, [
      ...messages,
      question,
      ChatMessage.ai('Done'),
    ]);
    await open(tester, ChatCompactionDialog(chat: next, current: () => true));
    expect(find.textContaining('After clearing'), findsOneWidget);
    expect(tester.getTopLeft(find.textContaining('Correction first')).dy,
        lessThan(tester.getTopLeft(find.textContaining('Earlier view')).dy));
    expect(find.text('Earlier messages recalled for turn 4'), findsOneWidget);
    final item = find.text('Source turn 1');
    await tester.ensureVisible(item);
    await tester.pumpAndSettle();
    await tester.tap(item);
    await tester.pumpAndSettle();
    expect(find.textContaining('Who left the greenhouse?'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'automatic retry progress and last failure survive a fresh dialog',
      (tester) async {
    await const CompactionOptions(enabled: true).save();
    final messages = [
      for (var i = 1; i <= 8; i++) ...[
        ChatMessage.humanText('Question $i'),
        ChatMessage.ai('答' * 200),
      ],
    ];
    final chat = ConversationCompaction('one', provider, messages);
    final pending = Completer<String>();
    final running = chat.schedule(
        current: () => true,
        inputTokens: 250000,
        request: (_) async => chat.progress.value.requests == 1
            ? 'invalid'
            : await pending.future);
    final view = ConversationCompaction('one', provider, messages);
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: ChatCompactionDialog(chat: view, current: () => true),
    ));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(view.running, isTrue);
    expect(view.progress.value, (requests: 2, retries: 1));
    expect(find.text('Automatic compaction in progress'), findsOneWidget);
    final l = L10n.of(tester.element(find.byType(ChatCompactionDialog)));
    expect(find.text(l.compactProgressCount(2, 1)), findsOneWidget);
    pending.complete('invalid');
    expect(await running, isFalse);
    await tester.pumpAndSettle();
    expect(find.textContaining('Last compaction failed.'), findsOneWidget);
    expect(
        find.textContaining('invalid notes or turn numbers'), findsOneWidget);
    expect(find.textContaining('Automatic compaction is on.'), findsOneWidget);
    expect(find.text('Rebuild summary'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
