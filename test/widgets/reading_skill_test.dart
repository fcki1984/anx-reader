import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reading_persona.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/companion_catalog.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/reading_skill.dart';
import 'package:anx_reader/service/ai/tools/companion_catalog_tool.dart';
import 'package:anx_reader/service/ai/tools/load_reading_skill.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/companion_catalog_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LocalRef extends Fake implements WidgetRef {
  final container = ProviderContainer();
  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
  });
  test('The eight methods are read-only and selected by a single skill ID', () {
    final tool = LoadReadingSkill();
    final before = Prefs().prefs.getKeys();
    expect(ReadingSkill.values.length, 8);
    for (final skill in ReadingSkill.values) {
      expect(tool.run({'skill': skill.name})['method'], skill.procedure);
    }
    expect(ReadingSkill.values.map((s) => s.procedure).toSet().length,
        ReadingSkill.values.length);
    expect(() => tool.run({'skill': 'custom'}), throwsFormatException);
    expect(() => tool.run({'skill': 'structure', 'goal': 'my goal'}),
        throwsFormatException);
    expect(Prefs().prefs.getKeys(), before);
    Prefs().useReadingSkills = false;
    expect(() => tool.run({'skill': 'structure'}), throwsStateError);
  });
  test('on-demand methods specify coverage, evidence and this analysis only',
      () {
    final tool = LoadReadingSkill();
    String method(String id) => tool.run({'skill': id})['method'] as String;
    expect(method('inspection'), contains('materials actually inspected'));
    expect(method('inspection'), contains('one specific place to start now'));
    expect(method('inspection'), contains('explain why'));
    expect(method('syntopical'),
        contains('listing only works for which you actually have passages'));
    expect(method('syntopical'), contains('never claim to have read them'));
    expect(method('critique'), contains('current analysis only'));
    expect(method('critique'), contains('objection or counterexample'));
    expect(AiReadingPersona.critical.systemInstruction,
        contains('one focused follow-up question'));
    expect(AiReadingPersona.critical.systemInstruction,
        isNot(contains('counterexample')));
    expect(AiReadingPersona.scholar.systemInstruction,
        contains('unverified historical context'));
    expect(AiReadingPersona.fromCode('critical'), AiReadingPersona.critical);
  });

  testWidgets('role picker describes the limits of each discussion style',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(410, 1050));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      home: CompanionCatalogPage(skills: false),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Ask me one more question'), findsOneWidget);
    expect(find.textContaining('automatically verify historical context'),
        findsOneWidget);
    expect(find.textContaining('translation template'), findsOneWidget);
    expect(find.textContaining('use Critical reading'), findsOneWidget);
    await tester.tap(find.text('Ask me one more question'));
    await tester.pumpAndSettle();
    expect(Prefs().aiReadingPersona, AiReadingPersona.critical);
  });

  test('Custom methods are local and pinned for each request', () async {
    const first = (name: 'Find examples', body: 'Private method one');
    const second = (name: 'Trace examples', body: 'Private method two');
    await CompanionCatalog.save(skill: true, draft: first);
    CatalogItem item() => CompanionCatalog.items(skill: true).single;
    final original = item();
    final tool = LoadReadingSkill();
    final query = {'skill': original.id};
    expect(CompanionCatalog.skillNames, contains(first.name));
    expect(CompanionCatalog.skillNames, isNot(contains(first.body)));
    expect(tool.run(query)['method'], first.body);
    await CompanionCatalog.save(skill: true, draft: second, original: original);
    expect(() => tool.run(query), throwsStateError);
    expect(LoadReadingSkill().run(query)['method'], second.body);
    await expectLater(CompanionCatalog.delete(original), throwsStateError);
    final active = LoadReadingSkill();
    await item().setEnabled(false);
    expect(CompanionCatalog.skillNames, isNot(contains(second.name)));
    expect(() => active.run(query), throwsStateError);
    expect(() => LoadReadingSkill().run(query), throwsFormatException);
    await item().restore();
    expect(item().current, first);
    expect(item().enabled, isFalse);
    await item().setEnabled(true);
    expect(LoadReadingSkill().run(query)['method'], first.body);
    expect((await Prefs().buildPrefsBackupMap()).toString(),
        isNot(contains(first.body)));
    await CompanionCatalog.delete(item());
    expect(CompanionCatalog.items(skill: true), isEmpty);
  });

  testWidgets('a downloaded skill stays off until its current text is enabled',
      (tester) async {
    const store = ReadingDataStore();
    const skills = ReadingData.skills;
    const id = 'skill-from-another-device';
    const query = {'skill': id};
    String definition(String name) =>
        jsonEncode({'name': name, 'body': 'Look up each example'});
    await store.apply(skills, {id: definition('Compare')}, () {});
    await tester.pumpWidget(const MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      home: CompanionCatalogPage(skills: true),
    ));
    await tester.pumpAndSettle();
    final toggle = find.byType(Switch);
    expect(tester.widget<Switch>(toggle).value, isFalse);
    expect(() => LoadReadingSkill().run(query), throwsFormatException);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    final offered = LoadReadingSkill();
    expect(offered.run(query)['method'], 'Look up each example');

    // The model sees the name before loading a method. A rename changes
    // when it may select the method even if the body stays the same.
    await store.apply(skills, {id: definition('Different use')}, () {});
    expect(() => offered.run(query), throwsStateError);
    expect(() => LoadReadingSkill().run(query), throwsFormatException);
    // A switch still showing the old version cannot reapply its contents.
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('Different use'), findsOneWidget);
    expect(tester.widget<Switch>(toggle).value, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(CompanionCatalog.skillNames, contains('Different use'));
    expect(LoadReadingSkill().run(query)['method'], 'Look up each example');
  });

  test('mixed sync keeps unchanged skill history, role edits and stale guards',
      () async {
    const store = ReadingDataStore();
    const skills = ReadingData.skills;
    const initial = (name: 'Find examples', body: 'First method');
    const local = (name: 'Use examples', body: 'Edited locally');
    await CompanionCatalog.save(skill: true, draft: initial);
    final original = CompanionCatalog.items(skill: true).single;
    final before = store.readPreferences(skills);
    await CompanionCatalog.save(skill: true, original: original, draft: local);
    await expectLater(
        store.apply(skills, {original.id: null}, () {}, expected: before),
        throwsA(isA<ThoughtChangedDuringSync>()));
    final current = store.readPreferences(skills);
    await store.apply(
        skills,
        {
          original.id: jsonEncode({'body': local.body, 'name': local.name}),
          'other': jsonEncode({'name': 'Different', 'body': 'Other method'}),
        },
        () {},
        expected: current);
    final saved = CompanionCatalog.items(skill: true)
        .singleWhere((item) => item.id == original.id);
    expect(saved.previous, initial);
    expect(saved.enabled, isTrue);
    expect(
        LoadReadingSkill().run({'skill': original.id})['method'], local.body);
    expect(CompanionCatalog.methods.containsKey('other'), isFalse);
    await store.apply(
        skills,
        {
          'other': jsonEncode({'name': 'Different', 'body': 'Remote update'}),
        },
        () {});
    expect(CompanionCatalog.methods.containsKey('other'), isFalse);

    await CompanionCatalog.save(skill: false, draft: initial);
    final role = CompanionCatalog.items(skill: false).single;
    await CompanionCatalog.selectRole(role);
    await store.apply(
        ReadingData.roles,
        {
          role.id:
              jsonEncode({'name': 'Tutor', 'body': 'New role instructions'})
        },
        () {});
    expect(CompanionCatalog.selectedRole?.id, role.id);
    expect(CompanionCatalog.selectedRole?.enabled, role.enabled);
    expect(CompanionCatalog.roleInstruction, 'New role instructions');
    await store.apply(ReadingData.roles, {role.id: null}, () {});
    expect(CompanionCatalog.selectedRole, isNull);
    expect(CompanionCatalog.roleInstruction,
        Prefs().aiReadingPersona.systemInstruction);
  });

  test(
      'Built-in roles remain selectable after editing or deleting a custom role',
      () async {
    for (final preset in AiReadingPersona.values) {
      await CompanionCatalog.selectPreset(preset);
      expect(CompanionCatalog.roleInstruction, preset.systemInstruction);
    }
    const a = (name: 'Muse', body: 'Use brief examples');
    const b = (name: 'New muse', body: 'Use longer examples');
    await CompanionCatalog.save(skill: false, draft: a);
    CatalogItem role() => CompanionCatalog.items(skill: false).single;
    final topic = SessionRole('own-role');
    await topic.select(role().id);
    expect(topic.instruction, a.body);
    await CompanionCatalog.selectRole(role());
    expect(CompanionCatalog.roleInstruction, a.body);
    await CompanionCatalog.save(skill: false, draft: b, original: role());
    expect(CompanionCatalog.roleInstruction, b.body);
    await CompanionCatalog.selectPreset(AiReadingPersona.scholar);
    expect(CompanionCatalog.selectedRole, isNull);
    await CompanionCatalog.selectRole(role());
    expect(topic.instruction, b.body);
    await CompanionCatalog.delete(role());
    expect(topic.instruction, AiReadingPersona.scholar.systemInstruction);
    expect(CompanionCatalog.roleInstruction,
        AiReadingPersona.scholar.systemInstruction);
  });

  for (final kind in ['role', 'skill']) {
    test(
        'Chat $kind changes require review each time and never send previous content back',
        () async {
      Prefs().enabledAiToolIds = [CompanionCatalogTool.id];
      final skill = kind == 'skill';
      final proposals = <CatalogDraft?>[];
      var accept = false;
      final tool = CompanionCatalogTool((isSkill, original, draft) async {
        expect(isSkill, skill);
        proposals.add(draft);
        return accept;
      });
      final create = {
        'kind': kind,
        'action': 'create',
        'name': 'Mine',
        'instructions': 'My first draft'
      };
      final edit = {
        ...create,
        'action': 'edit',
        'newName': 'New',
        'instructions': 'Revised'
      };
      final delete = {'kind': kind, 'action': 'delete', 'name': 'New'};
      List<CatalogItem> items() => CompanionCatalog.items(skill: skill);
      expect((await tool.run(create))['applied'], isFalse);
      expect(items(), isEmpty);
      accept = true;
      await tool.run(create);
      expect(items().single.body, 'My first draft');
      accept = false;
      await tool.run(edit);
      expect(items().single.name, 'Mine');
      accept = true;
      final response = await tool.run(edit);
      expect(response.toString(), isNot(contains('My first draft')));
      expect(items().single.body, 'Revised');
      accept = false;
      await tool.run(delete);
      expect(items().single.name, 'New');
      accept = true;
      await tool.run(delete);
      expect(items(), isEmpty);
      expect(proposals, hasLength(6));
      await expectLater(
          tool.run({...create, 'confirm': true}), throwsFormatException);
      await expectLater(tool.run(delete), throwsStateError);
      Prefs().enabledAiToolIds = [];
      await expectLater(tool.run(create), throwsStateError);
      expect(proposals, hasLength(6));
    });
  }

  testWidgets('A chat proposal shows both versions and waits for the reader',
      (tester) async {
    Prefs().enabledAiToolIds = [CompanionCatalogTool.id];
    await CompanionCatalog.save(
        skill: false, draft: (name: 'Tutor', body: 'Short examples'));
    await tester.pumpWidget(const MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        home: Scaffold(body: SizedBox())));
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(Scaffold));
    final tool = CompanionCatalogTool((skill, original, draft) =>
        confirmCatalogChange(context,
            skill: skill, original: original, draft: draft));
    Future<Map<String, dynamic>> propose() => tool.run({
          'kind': 'role',
          'action': 'edit',
          'name': 'Tutor',
          'instructions': 'Long examples'
        });
    final first = propose();
    await tester.pumpAndSettle();
    expect(find.text('Short examples'), findsOneWidget);
    expect(find.text('Long examples'), findsOneWidget);
    expect(CompanionCatalog.items(skill: false).single.body, 'Short examples');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect((await first)['applied'], isFalse);
    final second = propose();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect((await second)['applied'], isTrue);
    expect(CompanionCatalog.items(skill: false).single.body, 'Long examples');
  });

  testWidgets(
      'Create, revise, preview restore, disable and confirm deletion of a skill',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      home: CompanionCatalogPage(skills: true),
    ));
    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    await tester.pumpAndSettle();
    await tap(find.byIcon(Icons.add));
    expect(find.text('Draft with AI'), findsNothing);
    expect(find.textContaining('A skill needs only a method'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'My method');
    await tester.enterText(find.byType(TextField).last, 'Check examples');
    await tester.pumpAndSettle();
    expect(CompanionCatalog.items(skill: true), isEmpty);
    await tap(find.text('Save'));
    await tap(find.text('My method'));
    expect(find.textContaining('A skill needs only a method'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'Check claims');
    await tester.pumpAndSettle();
    await tap(find.text('Save'));
    await tap(find.text('My method'));
    await tap(find.text('Restore previous version'));
    expect(find.text('Check examples'), findsOneWidget);
    expect(CompanionCatalog.items(skill: true).single.body, 'Check claims');
    await tap(find.text('Save'));
    await tap(find.byType(Switch));
    expect(CompanionCatalog.items(skill: true).single.enabled, isFalse);
    await tap(find.text('My method'));
    await tap(find.byIcon(Icons.delete_outline));
    await tap(find.text('Cancel'));
    expect(CompanionCatalog.items(skill: true), hasLength(1));
    await tap(find.byIcon(Icons.delete_outline));
    await tap(find.text('Delete'));
    expect(CompanionCatalog.items(skill: true), isEmpty);
  });

  testWidgets('a disabled chat scenario blocks the trial and offers settings',
      (tester) async {
    await setAiScenarioEnabled(AiScenario.chat, false);
    await tester.pumpWidget(const MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      home: CompanionCatalogPage(skills: true),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'Check claims');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Try with AI'));
    await tester.tap(find.text('Try with AI'));
    await tester.pumpAndSettle();
    expect(find.textContaining('This AI task is off'), findsOneWidget);
    expect(find.text('Per-Scenario Model Routing'), findsOneWidget);
    expect(find.textContaining('Send this method'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Check claims'), findsOneWidget);
  });

  test(
      'Skill trial uses only the supplied sample and never saves automatically',
      () async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Map<String, dynamic>>[];
    server.listen((request) async {
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      const text = 'Which detail is important?';
      request.response.write(jsonEncode({
        'status': 'completed',
        'output': [
          {
            'type': 'message',
            'role': 'assistant',
            'content': [
              {'type': 'output_text', 'text': text}
            ]
          },
        ]
      }));
      await request.response.close();
    });
    final provider = AiProvider(
        id: 'fixture',
        title: 'Fixture',
        url: 'http://127.0.0.1:${server.port}/v1/responses',
        protocol: AiProtocol.responses,
        model: 'text',
        apiKeys: const [AiApiKey(id: 'local', key: 'fake')]);
    Prefs().saveAiProviders([provider]);
    Prefs().selectedAiService = provider.id;
    Prefs().aiCustomSystemPrompt = 'A private preference';
    final assistant = CatalogAssistant(() => true);
    const method = 'Ask for evidence';
    expect(
        await assistant.trySkill(
            locale: 'en', method: method, sample: 'Sample question'),
        'Which detail is important?');
    expect(requests, hasLength(1));
    expect(requests.single['input'].toString(), contains(method));
    expect(requests.single['input'].toString(), contains('Sample question'));
    expect(requests.toString(), isNot(contains('A private preference')));
    expect(requests.every((r) => !r.containsKey('tools')), isTrue);
    expect(CompanionCatalog.items(skill: true), isEmpty);
    expect(CompanionCatalog.items(skill: false), isEmpty);
  });

  test(
      'Book and free chats offer methods on demand. Disabled skills stay private.',
      () async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final ref = _LocalRef();
    addTearDown(() async {
      ref.container.dispose();
      await server.close(force: true);
    });
    final requests = <Map<String, dynamic>>[];
    server.listen((request) async {
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      final output = requests.length == 1
          ? {
              'type': 'function_call',
              'id': 'fc_1',
              'call_id': 'call_1',
              'name': LoadReadingSkill.id,
              'arguments': jsonEncode({'skill': 'critique'})
            }
          : {
              'type': 'message',
              'role': 'assistant',
              'content': [
                {'type': 'output_text', 'text': 'Try a counterexample.'}
              ]
            };
      request.response.write(jsonEncode({
        'status': 'completed',
        'output': [output]
      }));
      await request.response.close();
    });
    final provider = AiProvider(
        id: 'fixture',
        title: 'Fixture',
        url: 'http://127.0.0.1:${server.port}/v1/responses',
        protocol: AiProtocol.responses,
        model: 'text',
        apiKeys: const [AiApiKey(id: 'local', key: 'fake')]);
    Prefs().enabledAiToolIds = [];
    const customRole = (name: 'Tutor', body: 'Brief Socratic questions');
    const customSkill =
        (name: 'My comparisons', body: 'Private comparison instructions');
    await CompanionCatalog.save(skill: true, draft: customSkill);
    await CompanionCatalog.save(skill: false, draft: customRole);
    await CompanionCatalog.selectRole(
        CompanionCatalog.items(skill: false).single);
    Prefs().aiCustomSystemPrompt = 'Reply in short paragraphs';
    final book = Book.mock().copyWith(title: 'Meditations');
    final sources = ChatBookSources(book.id, skillBook: book);
    Future<String> ask(ChatBookSources? sources) =>
        aiGenerateStream([ChatMessage.humanText('How can I test this claim?')],
                explicitProvider: provider,
                ref: ref,
                useAgent: true,
                sources: sources)
            .last;
    final result = await ask(sources);
    expect(requests, hasLength(2));
    expect(requests.first['input'].toString(), contains(customRole.body));
    expect(requests.first['input'].toString(),
        contains(Prefs().aiCustomSystemPrompt));
    expect(requests.first['tools'].toString(), contains(customSkill.name));
    expect(requests.toString(), isNot(contains(customSkill.body)));
    expect(requests.first['tools'].toString(), contains(LoadReadingSkill.id));
    expect(requests.first.toString(),
        isNot(contains(ReadingSkill.critique.steps)));
    expect(
        requests[1]['input'].toString(), contains(ReadingSkill.critique.steps));
    expect(requests[1]['input'].toString(),
        isNot(contains(ReadingSkill.structure.steps)));
    final step = parseReasoningContent(result).toolSteps.single;
    expect(step.output, isNull);
    expect(step.input, contains('critique'));
    await SessionRole('quiet').select(AiReadingPersona.critical.code);
    await SessionTools('quiet').setAllOff(true);
    await aiGenerateStream(
            [ChatMessage.humanText('How can I test this claim?')],
            explicitProvider: provider,
            ref: ref,
            useAgent: true,
            sources: sources,
            sessionId: 'quiet')
        .drain<void>();
    expect(requests.last['tools'], isNull);
    expect(requests.last.toString(), isNot(contains(customSkill.name)));
    expect(requests.last.toString(), isNot(contains(customRole.body)));
    expect(requests.last.toString(),
        contains(AiReadingPersona.critical.systemInstruction));
    expect(CompanionCatalog.roleInstruction, customRole.body);
    for (final preset in [
      AiReadingPersona.scholar,
      AiReadingPersona.critical,
      AiReadingPersona.languageTutor
    ]) {
      await SessionRole('quiet').select(preset.code);
      await aiGenerateStream([
        ChatMessage.humanText(
            'Every choice is free. How can I test this claim?')
      ],
              explicitProvider: provider,
              ref: ref,
              useAgent: true,
              sources: sources,
              sessionId: 'quiet')
          .drain<void>();
      final sent = requests.last;
      expect(sent.toString(), contains(preset.systemInstruction));
      expect(sent['input'].toString(),
          contains('Every choice is free. How can I test this claim?'));
      expect(sent['input'].toString(),
          isNot(contains(ReadingSkill.critique.steps)));
      expect(sent['tools'], isNull);
    }
    await aiGenerateStream([ChatMessage.humanText('Translate this passage.')],
            explicitProvider: provider,
            scenario: AiScenario.translate,
            sessionId: 'quiet')
        .drain<void>();
    expect(requests.last.toString(),
        isNot(contains(AiReadingPersona.languageTutor.systemInstruction)));
    await const TavilySettings(enabled: true, url: 'https://example.org')
        .save();
    await SessionTools('network').setWeb(true);
    Prefs().enabledAiToolIds = [
      'book_content_search',
      'personal_memory',
      'companion_catalog',
      'notes_search'
    ];
    await aiGenerateStream([ChatMessage.humanText('请联网搜索，修改角色，记住我，找笔记')],
            explicitProvider: provider,
            ref: ref,
            useAgent: true,
            scenario: AiScenario.inline,
            discussion: true,
            sources: sources,
            sessionId: 'network')
        .drain<void>();
    final sent = requests.last;
    final names = (sent['tools'] as List).map((e) => e['name']);
    expect(
        names,
        unorderedEquals(
            ['book_content_search', 'notes_search', LoadReadingSkill.id]));
    expect(sent.toString(), isNot(contains(customRole.body)));
    expect(sent.toString(), isNot(contains(Prefs().aiCustomSystemPrompt)));
    expect(sent.toString(), contains('bookId ${book.id}'));
    // Private discussions only offer the notes tool for an explicit lookup.
    await aiGenerateStream([ChatMessage.humanText('为什么他拒绝了邀请？')],
            explicitProvider: provider,
            ref: ref,
            useAgent: true,
            scenario: AiScenario.inline,
            discussion: true,
            sources: sources,
            sessionId: 'network')
        .drain<void>();
    expect((requests.last['tools'] as List).map((e) => e['name']),
        unorderedEquals(['book_content_search', LoadReadingSkill.id]));
    Prefs().enabledAiToolIds = [];
    await ask(null);
    expect(requests.last.toString(), contains(customSkill.name));
    expect(requests.last['tools'].single['name'], LoadReadingSkill.id);
    expect(requests.last.toString(), isNot(contains(customSkill.body)));
    expect(requests.last.toString(), isNot(contains(book.title)));
    expect(requests.last.toString(), isNot(contains('Attached bookId')));
    Prefs().useReadingSkills = false;
    await ask(sources);
    expect(requests.last.toString(), isNot(contains(customSkill.name)));
    expect(requests.last['tools'].toString(),
        isNot(contains(LoadReadingSkill.id)));
  });
}
