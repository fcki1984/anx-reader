import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_failure.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Ref extends Fake implements WidgetRef {
  final container = ProviderContainer();
  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

void main() {
  late _Ref ref;
  late AiChat chat;
  late AiHistoryNotifier history;
  late AiProvider model;
  const route = AiRoute(providerId: 'offline', model: 'text');
  const pin = ChatCitation('A', 'pinned on sibling only');
  final calls = <String>[];
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final root = Directory.systemTemp.createTempSync('anx-branch-');
    testDocumentsPathOverride = '${root.path}/docs';
    testCacheDirOverride = root;
    addTearDown(() {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      root.deleteSync(recursive: true);
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    calls.clear();
    server.listen((request) async {
      calls.add(await utf8.decoder.bind(request).join());
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'status': 'completed',
        'output_text': 'Generated ${calls.length}',
      }));
      await request.response.close();
    });
    model = AiProvider(
      id: 'offline',
      title: 'Local',
      model: 'text',
      url: 'http://127.0.0.1:${server.port}/v1/responses',
      protocol: AiProtocol.responses,
      apiKeys: const [AiApiKey(id: 'a', key: 'dummy')],
    );
    Prefs().saveAiProviders([model]);
    Prefs().selectedAiService = model.id;
    Prefs().autoChatTitles = false;
    Prefs().enabledAiToolIds = [];
    ref = _Ref();
    addTearDown(ref.container.dispose);
    await ref.read(aiChatProvider.future);
    chat = ref.read(aiChatProvider.notifier);
    history = ref.read(aiHistoryProvider.notifier);
  });

  Future<AiChatHistoryEntry> open(AiChatHistoryEntry entry) async {
    await history.upsert(entry);
    final saved = history.findById(entry.id)!;
    chat.loadHistoryEntry(await AiHistoryStore.hydrateEntry(saved));
    return saved;
  }

  AiChatHistoryEntry example() => AiChatHistoryEntry(
        id: 'voyage',
        serviceId: 'offline',
        model: 'text',
        createdAt: 1,
        updatedAt: 2,
        completed: true,
        messageParents: const {3: 0},
        messages: [
          ChatMessage.humanText('What does the image mean?'),
          ChatMessage.ai('The first answer'),
          ChatMessage.humanText('First follow-up'),
          ChatMessage.ai('The second answer'),
          ChatMessage.humanText(ChatCitation.attach('Other topic', [pin])),
          ChatMessage.ai('Other conclusion'),
        ],
        usage: const {3: AiMessageUsage(inputTokens: 77)},
        sentAt: const {0: 7, 2: 9, 4: 11},
      );

  Future<void> send(String text, {bool retry = false}) {
    final stream = chat.sendMessageStream(text, ref, retry,
        scenario: AiScenario.chat, route: route, allowCompaction: true);
    return chat.startReply(stream, route);
  }

  test('selected path survives disk, photo, sibling pins and regeneration',
      () async {
    final photo = Uint8List.fromList(utf8.encode('private image data'));
    final sample = example();
    final entry = await open(sample.copyWith(
      messages: [
        ChatMessage.human(ChatMessageContent.multiModal([
          ChatMessageContent.text('Question with image'),
          ChatMessageContent.image(
              data: base64Encode(photo), mimeType: 'image/png'),
        ])),
        ...sample.messages.skip(1).take(2),
        ChatMessage.ai('Earlier conclusion'),
        ...sample.messages.skip(3),
      ],
      messageParents: {4: 0},
      usage: const {4: AiMessageUsage(inputTokens: 77)},
      sentAt: const {0: 7, 2: 9, 5: 11},
    ));
    await ChatPins(entry.id).update({pin.id});
    expect(entry.branchTips, [3, 6]);
    expect(chat.selectBranch(entry, 1), isFalse);
    expect(chat.selectBranch(entry, 3), isTrue);
    chat.clear();
    chat.loadHistoryEntry(await AiHistoryStore.hydrateEntry(entry));
    expect(chat.branchTip, 3);
    expect(chat.canContinue(entry), isTrue);
    final submitted = send('Go on');
    expect(chat.selectBranch(entry, 6), isFalse);
    await submitted;
    final payload = calls.single;
    for (final needle in [
      'Question with image',
      'The first answer',
      'Earlier conclusion',
      'Go on'
    ]) {
      expect(payload, contains(needle));
    }
    for (final needle in [
      'second answer',
      'Other conclusion',
      pin.text,
      base64Encode(photo),
      'anx-img-cache'
    ]) {
      expect(payload, isNot(contains(needle)));
    }
    final saved = (await AiHistoryStore.readHistory()).single;
    expect(saved.messageParents, {4: 0, 7: 3});
    expect(saved.branchTips, [6, 8]);
    expect(saved.usage[4]?.inputTokens, 77);
    expect(saved.sentAt[5], 11);
    final reloaded = await AiHistoryStore.hydrateEntry(saved);
    expect(extractChatMessageImageBytes(reloaded.messages.first).single, photo);
    chat.loadHistoryEntry(reloaded);
    expect(chat.selectBranch(history.findById(entry.id)!, 6), isTrue);
    await send(ChatCitation.attach('Other topic', [pin]), retry: true);
    final regenerated = (await AiHistoryStore.readHistory()).single;
    expect(regenerated.messageParents, {4: 0, 7: 3, 9: 5});
    expect(regenerated.branchTips, [6, 8, 9]);
    expect(regenerated.messages[6].contentAsString, 'Other conclusion');
    expect(regenerated.messages[8].contentAsString, 'Generated 1');
    expect(calls.last, contains('The second answer'));
    expect(calls.last, isNot(contains('The first answer')));
    expect(calls.last, isNot(contains('Other conclusion')));
    expect(calls.last, contains(pin.text));
  });

  test('different branch cannot reuse a compacted prefix or mixed transcript',
      () async {
    List<ChatMessage> turns(String label) => [
          for (var i = 0; i < 9; i++) ...[
            ChatMessage.humanText('$label question $i'),
            ChatMessage.ai('$label ${"text" * 140}'),
          ]
        ];
    final entry = await open(example().copyWith(
      messages: [...turns('north'), ...turns('south')],
      messageParents: {18: -1},
      sentAt: {},
      usage: {},
    ));
    expect(chat.selectBranch(entry, 17), isTrue);
    ConversationCompaction compact() => ConversationCompaction(
        entry.id, model, chat.branchMessages(entry, entry.messages));
    expect(
        await compact().compact(
            current: () => true,
            request: (prompt) async {
              expect(prompt.last.contentAsString, isNot(contains('south')));
              return '{"notes":[{"turn":1,"kind":"reader","text":"north summary"}],"supersedes":[]}';
            }),
        isTrue);
    expect(compact().saved?.count, 6);
    expect(chat.selectBranch(entry, 35), isTrue);
    expect(compact().saved, isNull);
    await send('Continue south');
    expect(calls.single, contains('south question'));
    expect(calls.single, isNot(contains('north')));
    expect(chat.selectBranch(history.findById(entry.id)!, 17), isTrue);
    await send('Continue north');
    expect(calls.last, contains('north summary'));
    expect(calls.last, isNot(contains('south')));
  });

  test('imported partial and empty AI turns reopen without issuing a request',
      () async {
    final source = jsonDecode(
            File('server/test/fixtures/import_chat.json').readAsStringSync())
        as List;
    for (final fromHub in source.cast<Map<String, dynamic>>()) {
      final original = AiChatHistoryEntry.fromSyncJson(
          Map.of(fromHub)..remove('interruption'));
      final entry = await open(AiChatHistoryEntry.fromSyncJson(fromHub));
      final persisted = (await AiHistoryStore.readHistory())
          .singleWhere((e) => e.id == entry.id);
      expect(jsonEncode(persisted.toJson()), jsonEncode(fromHub));
      expect(persisted.completed, isFalse);
      expect(persisted.interruption, AiFailure.interrupted);
      expect(persisted.cleanupVersion, original.cleanupVersion);
      expect(persisted.messageVersions, original.messageVersions);
      expect(chat.canContinue(entry), isTrue);
      expect(
          chat.sessionRoute ??
              aiDestination(ref.read(aiProvidersProvider), AiScenario.chat),
          route);
      expect(calls, isEmpty);
      chat.clear();
    }
    final last = history.findById('unfinished')!;
    chat.loadHistoryEntry(await AiHistoryStore.hydrateEntry(last));
    expect(calls, isEmpty);
    await send('继续这一问');
    expect(calls.single, contains('继续这一问'));
    expect(calls.single, contains('写下的前半句'));
    final saved = history.findById(last.id)!;
    expect(saved.completed, true);
    expect(saved.messageVersions.take(2), last.messageVersions);
    expect(saved.messages.last.contentAsString, 'Generated 1');
    expect(history.findById('placeholder')!.completed, false);
  });

  test('an unresolved checkpoint can be inspected without overwriting it',
      () async {
    final entry = await open(example().copyWith(completed: false));
    expect(chat.selectBranch(entry, 5), isTrue);
    expect(chat.canContinue(entry), isFalse);
    await expectLater(send('Hidden'), throwsStateError);
    expect(calls, isEmpty);
    expect((await AiHistoryStore.readHistory()).single.completed, isFalse);
  });
}
