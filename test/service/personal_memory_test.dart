import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/service/ai/ai_failure.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/service/ai/reading_memory.dart';
import 'package:anx_reader/service/ai/tools/personal_memory_tool.dart';
import 'package:anx_reader/widgets/ai/personal_memory_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _provider = AiProvider(
    id: 'memory-test',
    title: 'Local',
    url: 'http://127.0.0.1:1/v1',
    protocol: AiProtocol.responses,
    model: 'chat',
    models: ['background'],
    apiKeys: [AiApiKey(id: 'k', key: 'test')]);
const _route = AiRoute(providerId: 'memory-test', model: 'background');
const _app = MaterialApp(
  locale: Locale('en'),
  supportedLocales: L10n.supportedLocales,
  localizationsDelegates: L10n.localizationsDelegates,
  home: PersonalMemoryPage(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().saveAiProviders([_provider]);
  });

  test('merged originals survive edits, remain local and restore paused state',
      () async {
    const first = PersonalMemory('1', 'A', ['apple'], true, 'book');
    const second = PersonalMemory('2', 'B', [], false, null, automatic: true);
    await first.save();
    await second.save();
    await PersonalMemory.merge([first, second], 'A and B');
    final merged = PersonalMemory.all().single;
    expect(merged.enabled, isFalse);
    expect(PersonalMemory.relevant('apple', null), isEmpty);
    await merged.copyWith(text: 'Revised', enabled: true).save();
    expect(PersonalMemory.relevant('apple', null).single.text, 'Revised');
    await expectLater(merged.undoMerge(), throwsStateError);
    await PersonalMemory.all().single.undoMerge();
    final restored = PersonalMemory.all();
    expect(restored.map((m) => m.text), ['B', 'A']);
    expect(restored.first.enabled, isFalse);
    expect(restored.first.automatic, isTrue);
    expect(restored.last.source, 'book');
    expect(restored.last.tags, ['apple']);
    expect(ReadingMemory.hasLegacyEntries, isFalse);
  });

  test('opt-in sends only the latest unquoted text once to the chosen model',
      () async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Map>[];
    final lateReply = Completer<void>();
    final waiting = Completer<void>();
    final waitingRevocation = Completer<void>();
    final revokedReply = Completer<void>();
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      requests.add(jsonDecode(raw));
      if (requests.length == 3) {
        waiting.complete();
        await lateReply.future;
      } else if (requests.length == 4) {
        waitingRevocation.complete();
        await revokedReply.future;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'status': 'completed',
        'output_text': requests.length == 2
            ? '{"text":"made up"}'
            : '{"selected":[0,0,50],"text":"made up"}',
        'usage': {'input_tokens': 42, 'output_tokens': 7},
      }));
      await request.response.close();
    });
    Prefs().saveAiProviders(
        [_provider.copyWith(url: 'http://127.0.0.1:${server.port}/v1')]);
    final messages = [
      ChatMessage.humanText('old conversation'),
      ChatMessage.ai('old answer'),
      ChatMessage.humanText(const AiReadingQuoteContext(
        bookTitle: 'Book\nprivate title',
        chapterTitle: 'Author\rprivate chapter',
        selectedText: 'I love this passage\rsecret text.\r\nAnd this.',
        quickResult: 'Earlier answer\rsecret output.',
      ).buildPromptEnvelope('I prefer diagrams. Why?')),
      ChatMessage.ai('AI speculation'),
    ];
    expect(MemoryBackground.route, isNull);
    expect(MemoryBackground.enabled, isFalse);
    await MemoryBackground.schedule('s', messages);
    await MemoryBackground.setRules('Focus on learning goals.');
    await MemoryBackground.configure(_route, enabled: false);
    await MemoryBackground.schedule('s', messages);
    expect(requests, isEmpty);
    expect(MemoryBackground.lastCheck, isNull);
    await MemoryBackground.configure(_route,
        enabled: true, effort: AiReasoningEffort.low);
    await MemoryBackground.schedule(
        's', [ChatMessage.humanText('> Quote'), ChatMessage.ai('yes')]);
    await MemoryBackground.schedule(
        's', [ChatMessage.humanText('I like charts'), ChatMessage.ai('')]);
    await MemoryBackground.schedule('s', [
      ChatMessage.humanText('不要记住这句话。我喜欢图表。'),
      ChatMessage.ai('OK'),
    ]);
    expect(MemoryBackground.lastCheck?.result, MemoryCheckResult.skippedInput);
    await Future.wait([
      MemoryBackground.schedule('s', messages),
      MemoryBackground.schedule('s', messages)
    ]);
    expect(requests, hasLength(1));
    expect(requests.single['model'], 'background');
    expect(requests.single['reasoning'], {'effort': 'low'});
    expect(requests.single['tools'], isNull);
    expect(requests.single.toString(), contains('Focus on learning goals.'));
    expect(requests.single.toString(), contains('sensitive data'));
    expect(requests.single.toString(), contains('Return only JSON'));
    expect((requests.single['input'] as List).last['content'],
        '["I prefer diagrams."]');
    expect(requests.single.toString(), isNot(contains('old conversation')));
    expect(requests.single.toString(), isNot(contains('AI speculation')));
    expect(MemoryBackground.usage.inputTokens, 42);
    expect(MemoryBackground.usage.outputTokens, 7);
    expect(MemoryBackground.lastCheck?.result, MemoryCheckResult.saved);
    expect(PersonalMemory.all().single.text, 'I prefer diagrams.');
    expect(PersonalMemory.all().single.automatic, isTrue);
    expect(ReadingMemory.hasLegacyEntries, isFalse);
    expect((await Prefs().buildPrefsBackupMap()).toString(),
        isNot(contains('localReadingMemory')));
    await PersonalMemory.all().single.forget();
    await MemoryBackground.schedule('s', messages);
    expect(requests, hasLength(1));
    expect(
        MemoryBackground.lastCheck?.result, MemoryCheckResult.skippedDuplicate);
    messages.addAll([
      ChatMessage.humanText('I struggle with grammar.'),
      ChatMessage.ai('fine')
    ]);
    await MemoryBackground.schedule('s', messages);
    expect(requests.last.toString(), isNot(contains('diagrams')));
    expect(MemoryBackground.calls, 2);
    expect(MemoryBackground.usage.inputTokens, 84);
    expect(PersonalMemory.all(), isEmpty);
    // A failed reply is not automatically replayed after preferences reload.
    await Prefs().initPrefs();
    expect(MemoryBackground.lastCheck?.result, MemoryCheckResult.invalidResult);
    await MemoryBackground.schedule('s', messages);
    expect(requests, hasLength(2));
    final deleted = MemoryBackground.schedule('deleted', messages);
    MemoryBackground.cancelSession('deleted');
    await deleted;
    expect(requests, hasLength(2));
    final pending = MemoryBackground.schedule('another', messages);
    await waiting.future.timeout(const Duration(seconds: 5));
    MemoryBackground.cancelSession('another');
    lateReply.complete();
    await pending;
    expect(PersonalMemory.all(), isEmpty);
    expect(MemoryBackground.enabled, isTrue);
    final revoked = MemoryBackground.schedule('revoked', messages);
    await waitingRevocation.future.timeout(const Duration(seconds: 5));
    await MemoryBackground.configure(_route, enabled: false);
    revokedReply.complete();
    await revoked;
    expect(requests, hasLength(4));
    expect(PersonalMemory.all(), isEmpty);
    expect(MemoryBackground.lastCheck?.result, MemoryCheckResult.stopped);
  });

  test(
      'empty, unreadable and rejected extractions stay distinct without storing errors',
      () async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var count = 0;
    server.listen((request) async {
      await request.drain<void>();
      count++;
      if (count == 3) {
        request.response.statusCode = HttpStatus.unauthorized;
        request.response.write('private provider error');
      } else {
        request.response.write(jsonEncode({
          'status': 'completed',
          'output_text': count == 1 ? '{"selected":[]}' : '{invalid',
        }));
      }
      await request.response.close();
    });
    Prefs().saveAiProviders(
        [_provider.copyWith(url: 'http://127.0.0.1:${server.port}/v1')]);
    await MemoryBackground.configure(_route, enabled: true);
    for (final expected in [
      MemoryCheckResult.noNew,
      MemoryCheckResult.invalidResult,
      MemoryCheckResult.failed,
    ]) {
      await MemoryBackground.schedule('test', [
        ChatMessage.humanText('I prefer reading about topic $count.'),
        ChatMessage.ai('OK'),
      ]);
      expect(MemoryBackground.lastCheck?.result, expected);
    }
    expect(MemoryBackground.lastCheck?.failure, AiFailure.authentication);
    expect(
        Prefs()
            .prefs
            .getString('localReadingMemory.personal.background.lastCheck'),
        isNot(contains('private provider error')));
    expect(PersonalMemory.all(), isEmpty);
  });

  testWidgets('unavailable background model is reported locally without text',
      (tester) async {
    const route = AiRoute(providerId: 'missing', model: 'background');
    await MemoryBackground.configure(route, enabled: true);
    await MemoryBackground.schedule('private-session', [
      ChatMessage.humanText('I prefer yellow charts.'),
      ChatMessage.ai('OK'),
    ]);
    expect(MemoryBackground.calls, 0);
    expect(MemoryBackground.lastCheck?.result, MemoryCheckResult.skippedModel);
    final raw = Prefs()
        .prefs
        .getString('localReadingMemory.personal.background.lastCheck')!;
    expect(jsonDecode(raw).keys, unorderedEquals(['time', 'result']));
    expect(raw, isNot(contains('private-session')));
    expect(raw, isNot(contains('yellow charts')));
    expect((await Prefs().buildPrefsBackupMap()).toString(),
        isNot(contains('lastCheck')));
    await tester.pumpWidget(_app);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Automatic memory'));
    await tester.pumpAndSettle();
    expect(find.text('Last automatic memory check'), findsOneWidget);
    expect(
        find.textContaining(
            'Skipped because the selected model is unavailable'),
        findsOneWidget);
  });

  testWidgets(
      'used memories support direct corrections, pause and scoped removal',
      (tester) async {
    await const PersonalMemory('1', 'A', [], true, null).save();
    await const PersonalMemory('2', 'B', [], true, null).save();
    await tester.pumpWidget(const MaterialApp(
      locale: Locale('en'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: PersonalMemoryPage(usedIds: {'1'}),
    ));
    await tester.pumpAndSettle();
    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    expect(find.text('B'), findsNothing);
    await tap(find.text('Pause'));
    expect(PersonalMemory.relevant('any', null).single.id, '2');
    await tap(find.text('Edit'));
    expect(find.textContaining('Give counterexamples first'), findsOneWidget);
    expect(find.textContaining('book notes'), findsOneWidget);
    await tester.enterText(find.byType(TextFormField).first, 'A revised');
    await tap(find.text('Save'));
    expect(PersonalMemory.find('1')!.enabled, isFalse);
    await tap(find.text('Use in conversations'));
    expect(PersonalMemory.relevant('any', null).last.text, 'A revised');
    await tap(find.byType(PopupMenuButton<String>));
    await tap(find.text('Forget'));
    expect(find.textContaining('Existing chats and notes will keep their text'),
        findsOneWidget);
    await tap(find.text('Confirm'));
    expect(find.text('These memories have been removed.'), findsOneWidget);
    expect(PersonalMemory.all().single.id, '2');
  });

  testWidgets('extraction rules can be edited, cancelled and restored locally',
      (tester) async {
    await tester.pumpWidget(_app);
    await tester.pumpAndSettle();
    Future<void> tap(String label) async {
      final item = find.text(label).first;
      await tester.ensureVisible(item);
      await tester.pumpAndSettle();
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    await tap('Automatic memory');
    await tap('Extraction rules');
    expect(find.textContaining('lasting reading preferences'), findsWidgets);
    await tester.enterText(find.byType(TextFormField), 'Only reading goals.');
    await tap('Save');
    expect(MemoryBackground.customRules, 'Only reading goals.');
    expect(MemoryBackground.enabled, isFalse);
    expect(MemoryBackground.route, isNull);
    await tap('Extraction rules');
    await tap('Restore Default');
    await tap('Cancel');
    expect(MemoryBackground.customRules, 'Only reading goals.');
    await tap('Extraction rules');
    await tap('Restore Default');
    await tap('Save');
    expect(MemoryBackground.customRules, isNull);
  });

  testWidgets(
      'model choice requires separate consent, search and bulk pause work',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await const PersonalMemory('1', 'A', ['apple'], true, 'book').save();
    await const PersonalMemory('2', 'B', [], true, null).save();
    await tester.pumpWidget(_app);
    await tester.pumpAndSettle();
    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    await tap(find.text('Automatic memory').first);
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
        isNull);
    await tap(find.text('Background model'));
    await tap(find.text('Local · background'));
    expect(MemoryBackground.enabled, isFalse);
    expect(find.textContaining('extra paid request'), findsOneWidget);
    expect(
        find.textContaining(
            'Earlier chats, attached excerpts, replies and tool results are excluded'),
        findsOneWidget);
    await tap(find.byType(SwitchListTile));
    expect(MemoryBackground.enabled, isTrue);
    await tap(find.text('Automatic memory').first);
    await tester.enterText(find.byType(TextField), 'APPLE');
    await tester.pumpAndSettle();
    expect(find.text('A'), findsOneWidget);
    expect(find.text('B'), findsNothing);
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    await tap(find.byType(Checkbox).first);
    await tap(find.byTooltip('Select all results'));
    await tap(find.byIcon(Icons.pause));
    expect(PersonalMemory.all().every((m) => !m.enabled), isTrue);
    await tap(find.text('Paused').first);
    await tap(find.byType(Checkbox).first);
    await tap(find.byTooltip('Select all results'));
    await tap(find.byTooltip('Merge memories'));
    await tap(find.text('Save'));
    expect(PersonalMemory.all().single.originals, hasLength(2));
    await tap(find.byType(PopupMenuButton<String>));
    await tap(find.text('Undo merge'));
    await tap(find.text('Confirm'));
    expect(PersonalMemory.all().map((m) => m.text), ['B', 'A']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('tool changes wait for confirmation and respect cancellation',
      (tester) async {
    await tester.pumpWidget(_app);
    await tester.pumpAndSettle();
    final tool = PersonalMemoryTool(
        () => tester.element(find.byType(PersonalMemoryPage)));
    Future<void> execute(Map<String, dynamic> input, bool accept) async {
      final result = tool.run(input);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester
          .tap(accept ? find.byType(FilledButton) : find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await result, {'applied': accept});
    }

    await execute({'action': 'add', 'text': 'My reading goal'}, false);
    expect(PersonalMemory.all(), isEmpty);
    await execute({'action': 'add', 'text': 'My reading goal'}, true);
    final id = PersonalMemory.all().single.id;
    await execute({
      'action': 'edit',
      'ids': [id],
      'text': 'Updated goal'
    }, true);
    expect(PersonalMemory.all().single.text, 'Updated goal');
    await execute({
      'action': 'delete',
      'ids': [id]
    }, false);
    expect(PersonalMemory.all().single.id, id);
    await const PersonalMemory('2', 'Second', [], true, null).save();
    await execute({
      'action': 'merge',
      'ids': [id, '2'],
      'text': 'Merged goal'
    }, true);
    final merged = PersonalMemory.all().single;
    expect(merged.originals, hasLength(2));
    await execute({
      'action': 'delete',
      'ids': [merged.id]
    }, true);
    expect(PersonalMemory.all(), isEmpty);
    Prefs().enabledAiToolIds = [];
    await expectLater(
        tool.run({'action': 'add', 'text': 'Unexpected'}), throwsArgumentError);
    expect(PersonalMemory.all(), isEmpty);
  });
}
