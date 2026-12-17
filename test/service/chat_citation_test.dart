import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/widgets/ai/chat_citation_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });
  const a = ChatCitation('甲 · 一', '第一段\n\n下一段');
  const b = ChatCitation('乙 · 二', '替换规则，查找文章');
  const pins = ChatPins('first');
  final msg = ChatCitation.attach('对比这两段', [a, b]);
  final history = [
    ChatMessage.humanText(msg),
    ChatMessage.ai('理解了'),
    ChatMessage.humanText('追问')
  ];
  test(
      'multi-book passages round trip, without selecting tools or cross-chat pins',
      () async {
    expect(ChatCitation.parse(msg).map((e) => e.id), [a.id, b.id]);
    expect(ChatCitation.instruction(msg), '对比这两段');
    await pins.update({a.id});
    expect(pins.resolve(history).single.text, a.text);
    expect(const ChatPins('second').resolve(history), isEmpty);
    expect(pins.resolve(history.skip(1)), isEmpty);
    expect(
        (await Prefs().buildPrefsBackupMap())
            .keys
            .where((s) => s.startsWith(ChatPins.prefix)),
        isEmpty);
  });
  test('pin only supplements missing original turns and respects hard window',
      () async {
    await pins.update({a.id});
    const window = AiContextWindow(400);
    expect(pins.protect(history, history, window, 0), same(history));
    final compacted = [ChatMessage.system('brief'), history.last];
    final recovered = pins.protect(history, compacted, window, 0);
    expect(recovered.last.contentAsString, ChatCitation.attach('追问', [a]));
    expect(compacted.last.contentAsString, '追问');
    final long = [history.first, ChatMessage.ai('x' * 2000), history.last];
    final clipped = window.fit(pins.protect(long, long, window, 0));
    expect(clipped.single.contentAsString, ChatCitation.attach('追问', [a]));
    expect(() => pins.protect(history, compacted, window, 299),
        throwsA(isA<AiContextTooLong>()));
    final image = ChatMessageContent.image(data: 'YQ==', mimeType: 'image/png');
    final withPhoto = ChatMessage.human(
        ChatMessageContent.multiModal([ChatMessageContent.text('看图'), image]));
    final photo = pins
        .protect(history, [withPhoto], const AiContextWindow(8192), 0)
        .single as HumanChatMessage;
    expect((photo.content as ChatMessageContentMultiModal).parts.last, image);
    expect(photo.contentAsString, contains('甲'));
    await pins.update({});
    expect(pins.protect(history, compacted, window, 0), same(compacted));
  });
  testWidgets(
      'phone picker confirms only the selected chat exchange and omits reasoning',
      (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(340, 680);
    addTearDown(t.view.reset);
    ChatSelection? selection;
    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('zh', 'CN'),
        home: Scaffold(
            body: Builder(
                builder: (ctx) => TextButton(
                    onPressed: () async {
                      selection = await showModalBottomSheet<ChatSelection>(
                          context: ctx,
                          isScrollControlled: true,
                          builder: (_) => CitationPicker(history: [
                                AiChatHistoryEntry(
                                    id: 'e',
                                    serviceId: 'model',
                                    model: 'test',
                                    createdAt: 1,
                                    updatedAt: 2,
                                    completed: true,
                                    customTitle: '讨论',
                                    messages: [
                                      ChatMessage.humanText('问题一'),
                                      ChatMessage.ai('<think>隐藏内容</think>回答一'),
                                      ChatMessage.humanText('问题二'),
                                      ChatMessage.ai('回答二')
                                    ]),
                              ], initial: const (
                                items: [],
                                pinned: {}
                              ), alreadyPinned: const {}));
                    },
                    child: const Text('open'))))));
    await t.pumpAndSettle();
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('会话'));
    await t.pumpAndSettle();
    await t.tap(find.text('会话'));
    await t.pumpAndSettle();
    expect(find.textContaining('隐藏内容'), findsNothing);
    await t.tap(find.textContaining('问题一'));
    await t.pumpAndSettle();
    await t.tap(find.text('固定在本会话'));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('确认 ·'));
    await t.pumpAndSettle();
    expect(selection!.items.single.text, '问题一\n\n回答一');
    expect(selection!.pinned, {selection!.items.single.id});
  });
}
