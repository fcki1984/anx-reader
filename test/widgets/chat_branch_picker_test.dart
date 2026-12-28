import 'dart:io';
import 'dart:ui' as ui;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/ai/book_glossary.dart';
import 'package:anx_reader/widgets/ai/conversation_drawer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _History extends StateNotifier<AsyncValue<List<AiChatHistoryEntry>>>
    implements AiHistoryNotifier {
  _History(AiChatHistoryEntry item) : super(AsyncData([item]));
  void sync(AiChatHistoryEntry item) => state = AsyncData([item]);
  @override
  Future<bool> setActiveTip(String id, String version) async {
    final entry = findById(id)!;
    sync(entry.copyWith(activeTip: entry.messageVersions.indexOf(version)));
    return true;
  }

  @override
  AiChatHistoryEntry? findById(String id) =>
      state.requireValue.where((entry) => entry.id == id).firstOrNull;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Opt-in evidence only. Normal test runs have no dependency on host fonts.
final _capture = Platform.environment['ANX_NATIVE_CAPTURE'];
const _frame = ValueKey('native-capture');
Future<void> _save(WidgetTester t, String name) async {
  if (_capture == null) return;
  final boundary = t.renderObject<RenderRepaintBoundary>(find.byKey(_frame));
  await t.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    await File('$_capture/$name.png').writeAsBytes(data!.buffer.asUint8List());
    image.dispose();
  });
}

Future<void> _open(WidgetTester t, Widget page) async {
  await t.binding.setSurfaceSize(const Size(390, 844));
  addTearDown(() => t.binding.setSurfaceSize(null));
  if (_capture != null) {
    await t.runAsync(() async {
      final root = Platform.environment['FLUTTER_ROOT']!;
      for (final (family, path) in [
        (
          'MaterialIcons',
          '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf'
        ),
        (
          'Preview',
          '$root/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf'
        ),
        (
          'PreviewCjk',
          '/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf'
        )
      ]) {
        final loader = FontLoader(family)
          ..addFont(
              File(path).readAsBytes().then((b) => ByteData.sublistView(b)));
        await loader.load();
      }
    });
  }
  await t.pumpWidget(RepaintBoundary(
    key: _frame,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
          fontFamily: _capture == null ? null : 'Preview',
          fontFamilyFallback: _capture == null ? null : const ['PreviewCjk'],
          colorSchemeSeed: const Color(0xff386947)),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh', 'CN'),
      home: Scaffold(body: page),
    ),
  ));
  await t.pumpAndSettle();
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    Prefs().selectedAiService = 'local';
    Prefs().saveAiProviders([
      const AiProvider(
          id: 'local',
          title: '本地模型',
          model: 'text',
          protocol: AiProtocol.responses,
          url: 'https://example.invalid',
          apiKeys: [AiApiKey(id: 'a', key: 'dummy')])
    ]);
  });

  testWidgets(
      'a selected reply, its pins and the unsent draft survive a reorder',
      (t) async {
    const pin = ChatCitation('行旅记', '船离岸时，天还没亮。');
    final entry = AiChatHistoryEntry(
        id: 'voyage',
        customTitle: '渡口与离别',
        serviceId: 'local',
        model: 'text',
        createdAt: 1,
        updatedAt: 2,
        completed: true,
        messages: [
          ChatMessage.humanText('渡口在这一章有什么含义？'),
          ChatMessage.ai('作者在这里写的是离别。'),
          ChatMessage.humanText(ChatCitation.attach('哪些细节能看出来？', [pin])),
          ChatMessage.ai('天还没亮就出发，暗示来不及道别。'),
          ChatMessage.ai('渡口也可以理解为旅程的起点。'),
        ],
        messageParents: const {
          4: 0
        });
    await ChatPins(entry.id).update({pin.id});
    final history = _History(entry);
    await _open(
        t,
        ProviderScope(overrides: [
          aiHistoryProvider.overrideWith((ref) => history),
          conversationBooksProvider
              .overrideWith((ref) async => ConversationBooks([])),
        ], child: const AiChatStream()));
    final container =
        ProviderScope.containerOf(t.element(find.byType(AiChatStream)));
    final chat = container.read(aiChatProvider.notifier);
    chat.loadHistoryEntry(entry);
    await t.pumpAndSettle();
    expect(find.text('分支 2/2'), findsOneWidget);
    expect(find.byKey(const ValueKey('user-bubble-2')), findsNothing);
    expect(find.byType(InputChip), findsNothing);
    await t.enterText(find.byType(TextField), '再谈谈岸上的人。');
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('chat-branch')));
    await t.pumpAndSettle();
    await _save(t, 'branch-menu');
    await t.tap(find.byKey(const ValueKey('branch-3')));
    await t.pumpAndSettle();
    expect(find.text('分支 1/2'), findsOneWidget);
    expect(find.byKey(const ValueKey('user-bubble-2')), findsOneWidget);
    expect(find.byType(InputChip), findsOneWidget);
    expect(find.text('再谈谈岸上的人。'), findsOneWidget);
    await _save(t, 'branch-selected');
    final earlier = find.byKey(const ValueKey('regenerate-answer-1'));
    expect(earlier, findsOneWidget);
    final edit = find.byKey(const ValueKey('edit-question-0'));
    await t.ensureVisible(edit);
    await t.tap(edit);
    await t.pumpAndSettle();
    expect(t.widget<TextField>(find.byType(TextField)).controller!.text,
        '渡口在这一章有什么含义？');
    final editing = find.byKey(const ValueKey('chat-editing-question'));
    t.widget<InputChip>(editing).onDeleted!();
    await t.pumpAndSettle();
    expect(editing, findsNothing);
    expect(t.widget<TextField>(find.byType(TextField)).controller!.text,
        '再谈谈岸上的人。');
    final reordered = entry.copyWith(messages: [
      entry.messages.first,
      entry.messages.last,
      ...entry.messages.skip(1).take(3)
    ], messageParents: {
      2: 0
    });
    history.sync(reordered);
    await t.pumpAndSettle();
    expect(chat.branchTip, 4);
    expect(find.byKey(const ValueKey('user-bubble-3')), findsOneWidget);
    expect(find.byType(InputChip), findsOneWidget);
    expect(chat.selectBranch(entry, 4), isFalse);
    history.sync(reordered.copyWith(messages: [
      ...reordered.messages,
      ChatMessage.humanText('另一台设备的追问'),
      ChatMessage.ai('新回复'),
    ]));
    await t.pumpAndSettle();
    expect(chat.branchChanged, isTrue);
    expect(find.text('再谈谈岸上的人。'), findsOneWidget);
    expect(chat.canContinue(history.findById(entry.id)!), isFalse);
  });

  testWidgets('a stale glossary editor never replaces a newer translation',
      (t) async {
    await LibraryWorkspace.scheduleCloud({
      'url': 'https://example.invalid',
      'token': 'dummy',
      'libraryId': 'fixture',
      'generation': '1',
      'deviceId': 'a'
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    const lang = LangListEnum.simplifiedChinese;
    Prefs().fullTextTranslateTo = lang;
    final book = Book.mock().copyWith(title: '行旅记', md5: 'a' * 32);
    final key = 'md5:${book.md5}';
    await Prefs()
        .saveBookGlossary(key, lang, {'Ferry': '渡口', 'North Shore': '北岸'});
    await _open(
        t,
        Builder(
            builder: (context) => Center(
                child: TextButton(
                    onPressed: () => showBookGlossary(context, book),
                    child: const Text('打开')))));
    await t.tap(find.text('打开'));
    await t.pumpAndSettle();
    await _save(t, 'glossary');
    await t.tap(find.text('Ferry'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).last, '渡船');
    await Prefs().saveBookGlossary(key, lang, {'Ferry': '渡轮'});
    await t.pumpAndSettle();
    await t.tap(find.byType(FilledButton));
    await t.pumpAndSettle();
    expect(find.text('渡船'), findsOneWidget);
    expect(find.textContaining('译名表已更新'), findsOneWidget);
    expect(Prefs().bookGlossary(key, lang), contains('渡轮'));
  });
}
