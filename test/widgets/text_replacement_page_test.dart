import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/book_player/text_replacement.dart';
import 'package:anx_reader/widgets/reading_page/text_replacement_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  Future<void> open(WidgetTester t,
      {String? selection,
      required Future<List<String>> Function() chapter}) async {
    await t.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('zh', 'CN'),
        home: Builder(
            builder: (context) => Scaffold(
                body: TextButton(
                    onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => TextReplacementPage(
                                bookKey: 'book',
                                title: '沿河而上',
                                selection: selection,
                                chapter: chapter))),
                    child: const Text('正文入口'))))));
    await t.pumpAndSettle();
    await t.tap(find.text('正文入口'));
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder item) async {
    await t.ensureVisible(item);
    await t.tap(item);
    await t.pumpAndSettle();
  }

  testWidgets(
      'selection prefilled, preview does not save, deleting a phrase stays book-local',
      (t) async {
    await open(t,
        selection: '【广告】', chapter: () async => ['【广告】第一句', '第二句【广告】']);
    expect(find.text('【广告】'), findsOneWidget);
    await tap(t, find.text('预览这条规则'));
    expect(find.text('当前章节匹配处数 · 2'), findsOneWidget);
    expect(find.text('第一句'), findsOneWidget);
    expect(TextReplacement.load(), isEmpty);
    await tap(t, find.text('保存'));
    expect(find.text('正文入口'), findsOneWidget);
    final rule = TextReplacement.load().single;
    expect(rule.book, 'book');
    expect(rule.translation, isFalse);
    expect(rule.replacement, isEmpty);
  });

  testWidgets(
      'translation sample is offline, switching scopes and removing a rule leaves other books alone',
      (t) async {
    await TextReplacement.save(const [
      TextReplacement('other', 'only', book: 'another'),
      TextReplacement('云 港', '云港', book: 'book'),
    ]);
    var queries = 0;
    await open(t, chapter: () async {
      queries++;
      return [];
    });
    expect(find.text('other'), findsNothing);
    await tap(t, find.text('云 港'));
    await tap(t, find.text('所有 EPUB'));
    await tap(t, find.text('译文'));
    await t.enterText(find.byType(TextField).last, '消息来自云 港。');
    await t.pumpAndSettle();
    await tap(t, find.text('预览这条规则'));
    expect(find.text('消息来自云港。'), findsOneWidget);
    await tap(t, find.text('保存'));
    expect(queries, 0);
    expect(TextReplacement.load().last.book, isNull);
    expect(TextReplacement.load().last.translation, isTrue);
    await tap(t, find.byType(Switch).first);
    expect(TextReplacement.load().last.enabled, isFalse);
    await tap(t, find.text('云 港'));
    await tap(t, find.byIcon(Icons.delete_outline));
    await tap(t, find.text('删除').last);
    expect(TextReplacement.load().single.book, 'another');
  });
}
