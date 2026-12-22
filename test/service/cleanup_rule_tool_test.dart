import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/cleanup_rule_tool.dart';
import 'package:anx_reader/service/ai/tools/tool_selection.dart';
import 'package:anx_reader/service/book_player/text_replacement.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  testWidgets('only granted in the matching EPUB on explicit reader intent',
      (t) async {
    late WidgetRef ref;
    await t
        .pumpWidget(ProviderScope(child: Consumer(builder: (context, r, child) {
      ref = r;
      return const SizedBox();
    })));
    final reading = ref.read(currentReadingProvider.notifier);
    final context = AiToolContext(ref: ref, sources: ChatBookSources(1));
    const granted = [CleanupRuleTool.id];
    expect(AiToolRegistry.buildTools(context, granted), isEmpty);
    for (final (id, path) in [(1, 'x.pdf'), (2, 'x.epub'), (1, 'x.EPUB')]) {
      reading.start(CurrentReadingState(
          book: Book.mock().copyWith(id: id, filePath: path)));
      final tools = AiToolRegistry.buildTools(context, granted);
      if (id != 1 || path == 'x.pdf') {
        expect(tools, isEmpty);
        continue;
      }
      expect(AiToolRegistry.buildTools(context, []), isEmpty);
      expect(await selectTurnTools(tools, '> 帮我写一条净化规则\n\n这句话是什么意思？'), isEmpty);
      expect((await selectTurnTools(tools, '帮我写一条净化规则')).single.name,
          CleanupRuleTool.id);
    }
  });

  var key = 'local';
  var sampleRows = ['【广告】岸边的小船。'];
  var samples = 0;
  var refreshes = 0;
  Future<CleanupRuleTool> open(WidgetTester t) async {
    samples = refreshes = 0;
    key = 'local';
    await t.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: Locale('zh', 'CN'),
        home: Scaffold()));
    await t.pumpAndSettle();
    final context = t.element(find.byType(Scaffold));
    return CleanupRuleTool(() => (
          bookKey: key,
          title: '沿河而上',
          context: context,
          chapter: () async {
            samples++;
            return sampleRows;
          },
          refresh: () {
            refreshes++;
          }
        ));
  }

  Future<void> tap(WidgetTester t, String label) async {
    final button = find.text(label);
    await t.ensureVisible(button);
    await t.tap(button);
    await t.pumpAndSettle();
  }

  const create = {'action': 'create', 'find': '【广告】', 'replacement': ''};
  const others = [
    TextReplacement('global', 'shared', book: null),
    TextReplacement('other', 'private', book: 'another')
  ];

  testWidgets(
      'preview is local, editable and invalidated on change, cancel never writes',
      (t) async {
    await TextReplacement.save(others);
    final tool = await open(t);
    expect(await tool.run({'action': 'list'}), {'rules': []});
    expect(samples, 0);
    final cancelled = tool.run(create);
    await t.pumpAndSettle();
    expect(find.text('当前章节匹配处数 · 1'), findsOneWidget);
    expect(find.text('岸边的小船。'), findsOneWidget);
    expect(find.text('所有 EPUB'), findsNothing);
    expect(find.byIcon(Icons.delete_outline), findsNothing);
    expect(jsonEncode(TextReplacement.load()), jsonEncode(others));
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(await cancelled, {'cancelled': true});
    expect(refreshes, 0);
    final pending = tool.run(create);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).last, '序章 ');
    await t.pumpAndSettle();
    expect(
        t.widget<TextButton>(find.widgetWithText(TextButton, '保存')).onPressed,
        isNull);
    await tap(t, '预览这条规则');
    expect(find.text('序章 岸边的小船。'), findsOneWidget);
    await tap(t, '保存');
    final result = await pending;
    expect(result.keys, unorderedEquals(['action', 'id', 'enabled']));
    expect(refreshes, 1);
    expect(samples, 3);
    final rules = TextReplacement.load();
    expect(jsonEncode(rules.take(2).toList()), jsonEncode(others));
    expect(rules.last.replacement, '序章 ');
    expect(rules.last.book, 'local');
  });

  testWidgets('a later unintended removal can be reviewed before saving',
      (t) async {
    final tool = await open(t);
    sampleRows = ['【广告】甲', '【广告】乙', '【广告】丙', '标题【广告】原意'];
    addTearDown(() => sampleRows = ['【广告】岸边的小船。']);
    final draft = tool.run(create);
    await t.pumpAndSettle();
    expect(find.text('标题原意'), findsNothing);
    final more = find.textContaining(' · 1');
    await t.ensureVisible(more);
    await t.tap(more);
    await t.pumpAndSettle();
    expect(find.text('标题【广告】原意'), findsOneWidget);
    expect(find.text('标题原意'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect((await draft)['cancelled'], true);
    expect(TextReplacement.load(), isEmpty);
  });

  testWidgets(
      'update targets only listed book rules and preserves disabled translation scope',
      (t) async {
    await TextReplacement.save([
      ...others,
      const TextReplacement('云 港', '海港',
          book: 'local', translation: true, enabled: false)
    ]);
    final tool = await open(t);
    final listed = await tool.run({'action': 'list'});
    final item = (listed['rules'] as List).single as Map;
    expect(item['find'], '云 港');
    expect(item.containsKey('book'), isFalse);
    final update = {'action': 'update', 'id': item['id'], 'replacement': '云港'};
    final pending = tool.run(update);
    await t.pumpAndSettle();
    expect(find.text('云 港 → 海港'), findsOneWidget);
    expect(find.byIcon(Icons.delete_outline), findsNothing);
    expect(
        t.widget<TextButton>(find.widgetWithText(TextButton, '保存')).onPressed,
        isNull);
    await t.enterText(find.byType(TextField).last, '消息来自云 港。');
    await t.pumpAndSettle();
    await tap(t, '预览这条规则');
    expect(find.text('消息来自云港。'), findsOneWidget);
    await tap(t, '保存');
    expect((await pending)['enabled'], false);
    expect(samples, 0);
    final rules = TextReplacement.load();
    expect(rules.last.replacement, '云港');
    expect(rules.last.translation, isTrue);
    expect(rules.last.enabled, isFalse);
    expect(jsonEncode(rules.take(2).toList()), jsonEncode(others));
    await expectLater(tool.run(update), throwsFormatException);
  });

  testWidgets(
      'rejects deletion, forged scope, stale sessions and concurrent preference edits',
      (t) async {
    final tool = await open(t);
    for (final input in [
      {'action': 'delete'},
      {'action': 'create', 'find': '广告'},
      {...create, 'book': 'another'},
      {...create, 'enabled': true},
      {...create, 'find': ''},
      {...create, 'action': 'update', 'id': 'unknown'},
    ]) {
      await expectLater(tool.run(input), throwsFormatException);
    }
    for (final switchBook in [true, false]) {
      final rejected = expectLater(tool.run(create), throwsStateError);
      await t.pumpAndSettle();
      if (switchBook) {
        key = 'another';
      } else {
        await TextReplacement.save(others);
      }
      await tap(t, '保存');
      await rejected;
      key = 'local';
    }
    expect(jsonEncode(TextReplacement.load()), jsonEncode(others));
    expect(refreshes, 0);
  });
}
