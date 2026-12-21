import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/manage_chats_tool.dart';
import 'package:anx_reader/service/ai/tools/tool_selection.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/chat_management.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Ref extends Fake implements WidgetRef {
  final container = ProviderContainer();
  @override
  T read<T>(ProviderListenable<T> provider) => container.read(provider);
}

class _Edits extends Fake implements AiHistoryNotifier {
  final commits = <List<ChatMetadataEdit>>[];
  @override
  Future<List<ChatMetadataEdit>?> editMetadataBatch(
      List<ChatMetadataEdit> edits, bool Function() authorized) async {
    if (!authorized()) return null;
    commits.add(edits);
    return [for (final edit in edits) (before: edit.after, after: edit.before)];
  }
}

class _StaleEdits extends _Edits {
  _StaleEdits(this.latest);
  final AiChatHistoryEntry latest;
  bool refreshed = false;
  @override
  Future<void> refresh() async {
    refreshed = true;
  }

  @override
  AiChatHistoryEntry? findById(String id) =>
      refreshed && id == latest.id ? latest : null;
  @override
  Future<List<ChatMetadataEdit>?> editMetadataBatch(
      List<ChatMetadataEdit> edits, bool Function() authorized) async {
    if (!refreshed) return null;
    return super.editMetadataBatch(edits, authorized);
  }
}

AiChatHistoryEntry _entry(String id, {String? title}) => AiChatHistoryEntry(
    id: id,
    serviceId: 'private-service',
    model: 'private-model',
    createdAt: 1,
    updatedAt: 2,
    messages: [ChatMessage.humanText('secret message')],
    completed: true,
    generatedTitle: title,
    generatedTags: const ['before', 'keep'],
    bookTitle: 'River');

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  group('stored chats', () {
    late _Ref ref;
    late AiHistoryNotifier history;
    final a = _entry('private-a', title: 'Spring'), b = _entry('private-b');

    setUp(() async {
      final dir = Directory.systemTemp.createTempSync('anx-manage-');
      testDocumentsPathOverride = '${dir.path}/docs';
      testCacheDirOverride = dir;
      ref = _Ref();
      addTearDown(() async {
        ref.container.dispose();
        testDocumentsPathOverride = null;
        testCacheDirOverride = null;
        await dir.delete(recursive: true);
      });
      await ref.read(aiChatProvider.future);
      ref.read(aiChatProvider.notifier).restore([], sessionId: a.id);
      history = ref.read(aiHistoryProvider.notifier);
      await history.upsert(a);
      await history.upsert(b);
    });

    testWidgets(
        'registered tool proposes normalized changes through the app navigator',
        (t) async {
      await t.pumpWidget(MaterialApp(
          navigatorKey: navigatorKey,
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('zh', 'CN'),
          home: const Scaffold()));
      await t.pumpAndSettle();
      final ctx = AiToolContext(ref: ref, sessionId: a.id);
      final tool = AiToolRegistry.buildTools(ctx, [ManageChatsTool.id]).single;
      final data = await t.runAsync(() async {
        final output = await tool.invoke(
            tool.getInputFromJson({'action': 'search', 'currentOnly': true}));
        return jsonDecode(output as String)['data']['chats'].single as Map;
      });
      final pending = tool.invoke(tool.getInputFromJson({
        'action': 'update',
        'changes': [
          {
            'id': data!['id'],
            'title': '新标题',
            'addTags': ['#New', 'new'],
            'removeTags': ['BEFORE'],
            'archived': true
          }
        ]
      }));
      await t.pumpAndSettle();
      expect(find.text('Spring'), findsOneWidget);
      expect(find.textContaining('→ 新标题'), findsOneWidget);
      expect(find.textContaining('before · keep → keep · New'), findsOneWidget);
      expect(find.textContaining('归档会话'), findsOneWidget);
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(jsonDecode(await pending as String)['data'], {'cancelled': true});
      expect(history.findById(a.id)!.archived, isFalse);
    });

    test(
        'search returns metadata without transcript fallback, expires ids and checks active session',
        () async {
      final ctx = AiToolContext(ref: ref, sessionId: a.id);
      final granted = AiToolRegistry.buildTools(ctx, [ManageChatsTool.id]);
      expect(granted.single.name, ManageChatsTool.id);
      expect(
          AiToolRegistry.buildTools(
              AiToolContext(ref: ref, sessionId: a.id, discussion: true),
              [ManageChatsTool.id]),
          isEmpty);
      expect(await selectTurnTools(granted, '> 归档会话\n解释这句话'), isEmpty);
      final tool = ManageChatsTool(ctx);
      final found = await tool.run({'action': 'search', 'query': 'river'});
      expect(found['chats'], hasLength(2));
      for (final private in ['private-', 'secret message']) {
        expect(jsonEncode(found), isNot(contains(private)));
      }
      final first = found['chats'].first['id'];
      expect(
          (await tool
              .run({'action': 'search', 'query': 'secret message'}))['chats'],
          isEmpty);
      final current = await tool.run({'action': 'search', 'currentOnly': true});
      expect(current['chats'].single['title'], 'Spring');
      for (final input in [
        {'action': 'delete'},
        {'action': 'search', 'messages': true},
        {
          'action': 'update',
          'changes': [
            {'id': first, 'archived': true}
          ]
        },
        {
          'action': 'update',
          'changes': [
            {'id': a.id, 'archived': true}
          ]
        },
        {
          'action': 'update',
          'changes': [
            {'id': current['chats'].single['id'], 'delete': true}
          ]
        },
      ]) {
        await expectLater(tool.run(input), throwsFormatException);
      }
      await SessionTools(a.id).setEnabled(ManageChatsTool.id, false);
      await expectLater(tool.run({'action': 'search'}), throwsStateError);
      await SessionTools(a.id).followGlobal();
      ref.read(aiChatProvider.notifier).restore([], sessionId: b.id);
      await expectLater(tool.run({'action': 'search'}), throwsStateError);
    });

    test('a pin or a reverted metadata change invalidates the whole batch',
        () async {
      final edits = [
        for (final item in [a, b])
          (before: item, after: item.copyWith(archived: true))
      ];
      var checks = 0;
      expect(
          await history.editMetadataBatch(edits, () => ++checks == 1), isNull);
      expect(
          (await AiHistoryStore.readHistory()).any((e) => e.archived), isFalse);
      await history.setPinned(a.id, true);
      expect(await history.editMetadataBatch(edits, () => true), isNull);
      await history.setPinned(a.id, false);
      expect(await history.editMetadataBatch(edits, () => true), isNull);
      expect(history.findById(b.id)!.archived, isFalse);
    });

    test('batch and undo preserve transcripts, automatic tags and sync stamps',
        () async {
      final changes = [
        (
          before: a,
          after: a.copyWith(
              customTitle: 'Rain',
              customTags: ['keep', 'after'],
              archived: true)
        ),
        (before: b, after: b.copyWith(archived: true)),
      ];
      final undo = await history.editMetadataBatch(changes, () => true);
      final changed = history.findById(a.id)!;
      expect(changed.fieldUpdates.keys,
          unorderedEquals(['customTitle', 'customTags', 'archived']));
      expect(changed.displayTitle, 'Rain');
      expect(changed.tags, ['keep', 'after']);
      expect(history.findById(b.id)!.archived, isTrue);
      await history
          .upsert(changed.copyWith(messages: [ChatMessage.ai('new reply')]));
      expect(await history.editMetadataBatch(undo!, () => true), isNotNull);
      final restored = history.findById(a.id)!;
      expect(restored.displayTitle, 'Spring');
      expect(restored.customTags, isNull);
      expect(restored.archived, isFalse);
      expect(restored.fieldUpdates['customTags'],
          greaterThan(changed.fieldUpdates['customTags']!));
      expect((restored.messages.single as AIChatMessage).content, 'new reply');
      expect(history.findById(b.id)!.archived, isFalse);
      await history.upsert(changed);
      expect(history.findById(a.id)!.customTags, isNull);
    });

    test(
        'stale preview, removal, permission loss and stale undo cannot overwrite newer changes',
        () async {
      final edits = [
        for (final entry in [a, b])
          (before: entry, after: entry.copyWith(archived: true))
      ];
      expect(await history.editMetadataBatch(edits, () => false), isNull);
      final undo = await history.editMetadataBatch(edits, () => true);
      await history.rename(b.id, 'manual title');
      expect(await history.editMetadataBatch(undo!, () => true), isNull);
      expect(history.findById(a.id)!.archived, isTrue);
      expect(history.findById(b.id)!.displayTitle, 'manual title');
      await history.remove(b.id);
      expect(await history.editMetadataBatch(undo, () => true), isNull);
      expect((await AiHistoryStore.readHistory()).single.archived, isTrue);
    });
  });
  testWidgets(
      'review starts with no batch selected; cancel, choose one and undo',
      (t) async {
    await t.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: Locale('zh', 'CN'),
        home: Scaffold()));
    await t.pumpAndSettle();
    final host = t.element(find.byType(Scaffold));
    final history = _Edits();
    final edits = [
      for (final entry in [_entry('a', title: '春雨'), _entry('b', title: '渡口')])
        (
          before: entry,
          after: entry.copyWith(
              customTitle: '修改后的标题', customTags: ['keep'], archived: true)
        )
    ];
    final cancelled = reviewChatChanges(host, edits, history, () => true);
    await t.pumpAndSettle();
    expect(t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(await cancelled, {'cancelled': true});
    expect(history.commits, isEmpty);
    final changed = reviewChatChanges(host, edits, history, () => true);
    await t.pumpAndSettle();
    await t.tap(find.text('春雨'));
    await t.pumpAndSettle();
    await t.tap(find.text('应用 (1)'));
    await t.pumpAndSettle();
    expect(history.commits.single.single.before.id, 'a');
    await t.tap(find.text('撤销'));
    await t.pumpAndSettle();
    final result = await changed;
    expect(result['undone'], true);
    expect(result['undoCount'], 1);
    expect(find.textContaining('已撤销会话修改 · 1'), findsOneWidget);
    expect(history.commits.last.single.after.displayTitle, '春雨');
  });

  testWidgets(
      'a changed preview reloads and requires an explicit new selection',
      (t) async {
    await t.pumpWidget(const MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: Locale('zh', 'CN'),
        home: Scaffold()));
    await t.pumpAndSettle();
    final host = t.element(find.byType(Scaffold));
    final old = _entry('a', title: 'Spring');
    final latest = old.copyWith(customTitle: 'Rain', customTags: ['Manual']);
    final history = _StaleEdits(latest);
    ChatMetadataEdit addTag(AiChatHistoryEntry item) => (
          before: item,
          after: item.copyWith(customTags: [...item.tags, 'Keep'])
        );
    final pending = reviewChatChanges(host, [addTag(old)], history, () => true,
        replan: addTag);
    await t.pumpAndSettle();
    await t.tap(find.text('应用 (1)'));
    await t.pumpAndSettle();
    expect(find.text('Rain'), findsOneWidget);
    expect(find.textContaining('Manual → Manual · Keep'), findsOneWidget);
    expect(find.textContaining('已刷新预览'), findsOneWidget);
    expect(t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    expect(history.commits, isEmpty);
    await t.tap(find.text('Rain'));
    await t.pumpAndSettle();
    await t.tap(find.text('应用 (1)'));
    await t.pumpAndSettle();
    expect(history.commits.single.single.after.tags, ['Manual', 'Keep']);
    await t.tap(find.byType(FilledButton));
    await t.pumpAndSettle();
    expect((await pending)['applied'], 1);
  });
}
