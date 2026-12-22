import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/chapter_split_presets.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/settings_page/subpage/chapter_split_rules_page.dart';
import 'package:anx_reader/service/ai/tools/chapter_rule_tool.dart';
import 'package:anx_reader/service/book_player/epub_outline.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:anx_reader/widgets/reading_page/widgets/epub_outline_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Web implements EpubWebViewController {
  final scripts = <String>[];
  var empty = false;

  @override
  Future<EpubJavaScriptResult> callAsyncJavaScript(
      {required String functionBody}) async {
    scripts.add(functionBody);
    if (functionBody.contains('getChapterContentByHref')) {
      return EpubJavaScriptResult(value: 'Sample text for chapter');
    }
    if (functionBody.contains('"supplement":true')) {
      return EpubJavaScriptResult(
          value: jsonEncode([
        for (final (i, label) in ['Book A', 'First', 'Book B', 'First'].indexed)
          {
            'href': i.isEven ? 'book$i.xhtml' : 'epubcfi(/6/${2 * i}!/4/2/1:0)',
            if (i.isEven) 'position': 'epubcfi(/6/${2 * (i + 1)}!/4)',
            'label': label,
            'fraction': i / 4,
            'rank': i.isEven ? 1 : 101,
          },
      ]));
    }
    const labels = ['第一卷', '第一章', '第一节', '第二节', '第二章', '第二卷'];
    return EpubJavaScriptResult(
        value: jsonEncode([
      if (!empty)
        for (final (i, label) in labels.indexed)
          {
            'href': 'epubcfi(/6/2[book]!/4/2/${2 * (i + 1)}[id$i]/1:0)',
            'label': label,
            'rank': [1, 2, 3, 3, 2, 1][i],
            'fraction': i / labels.length,
          },
    ]));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await L10n.delegate.load(const Locale('en'));
    await L10n.delegate.load(const Locale('zh', 'CN'));
  });
  test(
      'chapter lookup uses the active outline and keeps children within a volume',
      () {
    TocItem row(String href, [List<TocItem> children = const []]) => TocItem(
          id: href,
          href: href,
          label: href,
          subitems: children,
          level: 1,
          startPage: 0,
          startPercentage: 0,
        );
    final repeated = row('Same title');
    final original = EpubOutline.original([
      row('A', [
        row('Chapter', [row('Same title')])
      ]),
      row('B', [repeated]),
    ]);
    expect(original.previewLabel(repeated), 'B › Same title');
    expect(OutlineComparison(original).duplicates, isEmpty);
    final duplicate = OutlineComparison(EpubOutline.original([
      row('A', [row('Chapter'), row('Chapter')]),
      row('B', [row('Chapter')]),
    ]));
    expect(duplicate.duplicates, ['A › Chapter']);
    expect(duplicate.missing, isEmpty);
    final items = [
      row('v1', [row('a'), row('b'), row('b')]),
      row('v2', [row('c'), row('d')]),
    ];
    expect(nextChapterHref(items, 'a'), 'b');
    expect(nextChapterHref(items, 'b'), 'v2');
    expect(nextChapterHref(items, 'v1'), 'v2');
    expect(nextChapterHref(items, 'd'), isNull);
    expect(nextChapterHref(items, 'missing'), isNull);
  });

  late Book book;
  late _Web web;
  final original = [
    TocItem(
        id: '1',
        href: 'text.xhtml',
        label: 'Original',
        level: 1,
        startPage: 0,
        startPercentage: 0,
        subitems: const []),
  ];
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    book = Book.mock().copyWith(
        filePath: 'book.epub',
        lastReadPosition: 'epubcfi(/6/2[book]!/4/2,/6/1:1,/8/1:3)');
    web = _Web();
  });

  test('a book keeps the old outline after a synced edit or deletion',
      () async {
    final rule = getDefaultChapterSplitRule()
        .copyWith(id: 'private', isBuiltin: false, name: 'Old heading');
    Prefs().chapterSplitCustomRules = [rule];
    final current = await EpubOutline.open(book, original, web);
    await (await current.preview(web, EpubOutlineSource.rule, rule))
        .apply(book);
    expect(EpubOutline.outdatedRules([book]), isEmpty);
    Prefs().chapterSplitCustomRules = [rule.copyWith(name: 'New label')];
    expect(EpubOutline.outdatedRules([book]), isEmpty);
    Prefs().chapterSplitCustomRules = [rule.copyWith(pattern: 'new heading')];
    expect(EpubOutline.outdatedRules([book, book.copyWith(id: 9)]).single.title,
        book.title);
    Prefs().chapterSplitCustomRules = [];
    expect(EpubOutline.outdatedRules([book]).single.rule, 'Old heading');
    expect((await EpubOutline.open(book, original, web)).rule?.pattern,
        rule.pattern);
  });

  test(
      'preview builds volume and section trees without changing the existing outline or CFI',
      () async {
    final current = await EpubOutline.open(book, original, web);
    expect(web.scripts, isEmpty);
    final preview = await current.preview(
        web, EpubOutlineSource.rule, getDefaultChapterSplitRule());
    expect(preview.items.map((e) => e.label), ['第一卷', '第二卷']);
    expect(preview.items.first.subitems.map((e) => e.label), ['第一章', '第二章']);
    expect(preview.items.first.subitems.first.subitems.map((e) => e.label),
        ['第一节', '第二节']);
    expect(preview.at(book.lastReadPosition)?.label, '第一节');
    expect(preview.at(book.lastReadPosition, offset: 1)?.label, '第二节');
    expect(
        preview
            .at(book.lastReadPosition,
                preferredHref: preview.flat[3].href, offset: 1)
            ?.label,
        '第二章');
    expect(preview.at('epubcfi(/6/2!/4/2/10/1:3)', offset: -1)?.label, '第二节');
    expect((await EpubOutline.open(book, original, web)).items, same(original));
    expect(web.scripts, hasLength(1));
    expect(web.scripts.single, contains('default_chapter_rule'));
    expect(book.lastReadPosition, 'epubcfi(/6/2[book]!/4/2,/6/1:1,/8/1:3)');
  });

  test(
      'apply, reopen the same book, isolate other books and restore without scanning again',
      () async {
    final selected = await EpubOutline.original(original)
        .preview(web, EpubOutlineSource.headings, null);
    final update = EpubOutline.changesFor(book).first;
    await selected.apply(book);
    expect(await update, same(selected));
    expect((await EpubOutline.open(book, original, web)).source,
        EpubOutlineSource.headings);
    expect(
        (await EpubOutline.open(book.copyWith(id: book.id + 1), original, web))
            .items,
        same(original));
    expect(
        (await Prefs().buildPrefsBackupMap())
            .keys
            .where((k) => k.startsWith('localEpubOutline.')),
        isEmpty);
    expect(web.scripts, hasLength(2));
    await (await selected.preview(web, EpubOutlineSource.original, null))
        .apply(book);
    expect((await EpubOutline.open(book, original, web)).items, same(original));
    expect(web.scripts, hasLength(2));
  });

  test(
      'empty match cannot replace contents and unavailable headings fall back safely',
      () async {
    final selected = await EpubOutline.original(original)
        .preview(web, EpubOutlineSource.rule, getDefaultChapterSplitRule());
    await selected.apply(book);
    final restored = await EpubOutline.open(book, original, web);
    expect(restored.rule!.pattern, getDefaultChapterSplitRule().pattern);
    web.empty = true;
    final empty = await selected.preview(web, EpubOutlineSource.headings, null);
    await expectLater(empty.apply(book), throwsStateError);
    expect((await EpubOutline.open(book, original, web)).items, same(original));
  });

  test(
      'supplement keeps publisher links, position lookup, and a recoverable cache',
      () async {
    final cache = await Directory.systemTemp.createTemp('outline');
    testCacheDirOverride = cache;
    addTearDown(() async {
      testCacheDirOverride = null;
      await cache.delete(recursive: true);
    });
    final revision = book.copyWith(md5: 'abc');
    final outline = await EpubOutline.original(original)
        .preview(web, EpubOutlineSource.supplement, null);
    expect(outline.items.map((e) => e.label), ['Book A', 'Book B']);
    expect(outline.items.last.subitems.single.label, 'First');
    expect(outline.at('epubcfi(/6/6!/4/1:1)')?.href, 'book2.xhtml');
    expect(outline.at('epubcfi(/6/6!/4/2/1:2)', offset: -1)?.label, 'Book B');
    await outline.apply(revision);
    final reopened = await EpubOutline.open(revision, original, web);
    expect(reopened.source, EpubOutlineSource.supplement);
    expect(web.scripts, hasLength(1));
    expect(
        (await EpubOutline.open(revision.copyWith(md5: 'def'), original, web))
            .items,
        same(original));
    final file = cache.listSync(recursive: true).whereType<File>().single;
    await file.writeAsString('corrupt json');
    expect((await EpubOutline.open(revision, original, web)).source,
        EpubOutlineSource.supplement);
    expect(web.scripts, hasLength(2));
    await EpubOutline.original(original).apply(revision);
    expect((await EpubOutline.open(revision, original, web)).items,
        same(original));
  });

  testWidgets(
      'chat rule operations require review and cannot overwrite built-ins',
      (tester) async {
    late BuildContext context;
    var active = EpubOutline.original(original);
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: Builder(builder: (ctx) {
        context = ctx;
        return const Scaffold();
      }),
    ));
    await tester.pumpAndSettle();
    final tool = ChapterRuleTool(
        () => (book: book, outline: active, web: web, context: context));
    Future<Map<String, dynamic>> run(
        Map<String, dynamic> input, String verb) async {
      final result = tool.run(input);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, verb));
      await tester.pumpAndSettle();
      return result;
    }

    final l = L10n.of(context);
    expect((await tool.run({'action': 'analyze'}))['headingCount'], 6);
    await expectLater(
        tool.run({'action': 'delete', 'id': 'default_chapter_rule'}),
        throwsFormatException);
    await expectLater(tool.run({'action': 'preview', 'pattern': '.*'}),
        throwsFormatException);
    final draft = {
      'action': 'create',
      'pattern': '^Chapter',
      'name': 'Example'
    };
    final draftPreview = await tool.run({
      'action': 'preview',
      'pattern': '^Chapter',
      'name': 'Example',
    });
    expect(draftPreview['matches'], 6);
    expect(draftPreview['bookId'], book.id);
    expect(draftPreview['unmatchedExamples'], ['Original']);
    expect(draftPreview['repeatedSiblingTitles'], 0);
    web.empty = true;
    final empty = tool.run(draft);
    await tester.pumpAndSettle();
    expect(find.textContaining(l.toolChapterEmpty), findsOneWidget);
    expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, l.commonSave))
            .onPressed,
        isNull);
    await tester.tap(find.widgetWithText(TextButton, l.commonCancel));
    await tester.pumpAndSettle();
    expect((await empty)['cancelled'], true);
    expect(Prefs().chapterSplitCustomRules, isEmpty);
    web.empty = false;
    expect(draftPreview['entries'], contains('第一卷 › 第一章 › 第一节'));
    expect(draftPreview['truncated'], false);
    expect((await run(draft, l.commonCancel))['cancelled'], true);
    expect(Prefs().chapterSplitCustomRules, isEmpty);
    final id = (await run(draft, l.commonSave))['id'];
    expect(Prefs().chapterSplitCustomRules.single.id, id);
    expect((await EpubOutline.open(book, original, web)).items, same(original));
    await run({'action': 'update', 'id': id, 'pattern': '^Part'}, l.commonSave);
    expect(Prefs().chapterSplitCustomRules.single.pattern, '^Part');
    await run({'action': 'apply', 'id': id}, l.commonApply);
    active = await EpubOutline.open(book, original, web);
    expect(active.rule?.id, id);
    await run({'action': 'delete', 'id': id}, l.commonDelete);
    expect(Prefs().chapterSplitCustomRules, isEmpty);
    expect((await EpubOutline.open(book, original, web)).items, same(original));
  });

  testWidgets('chapter presets show side-by-side Chinese examples',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh', 'CN'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: const ChapterSplitRulesPage(),
    ));
    await tester.pumpAndSettle();
    expect(find.text('中文标题示例'), findsOneWidget);
    expect(find.textContaining('第一章 起始之地'), findsWidgets);
    expect(find.textContaining('第一节 出发'), findsWidgets);
    expect(find.textContaining('第十二回 故人相见'), findsWidgets);
    expect(find.textContaining('第一章 提到的例子'), findsOneWidget);
    expect(getDefaultChapterSplitRule().buildRegExp().hasMatch('第一章 提到的例子'),
        isTrue);
  });

  testWidgets(
      'edit and delete the applied rule in the book without replacing the global default',
      (tester) async {
    final custom = getDefaultChapterSplitRule().copyWith(
      id: 'custom_demo',
      name: 'Demo',
      pattern: '^Chapter',
      isBuiltin: false,
    );
    Prefs().saveCustomChapterSplitRule(custom);
    final selected = await EpubOutline.original(original)
        .preview(web, EpubOutlineSource.rule, custom);
    await selected.apply(book);
    await tester.binding.setSurfaceSize(const Size(320, 620));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh', 'CN'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: Scaffold(
          body: Builder(
              builder: (context) => TextButton(
                  onPressed: () =>
                      showEpubOutline(context, book, selected, web),
                  child: const Text('Open')))),
    ));
    await tester.pumpAndSettle();
    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    await tap(find.text('Open'));
    await tap(find.byIcon(Icons.edit_outlined));
    expect(find.text('让 AI 修正规则'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'Edited');
    await tap(find.text('保存'));
    expect(Prefs().chapterSplitCustomRules.single.name, 'Edited');
    expect((await EpubOutline.open(book, original, web)).rule?.name, 'Demo');
    await tap(find.byIcon(Icons.delete_outline));
    await tap(find.text('取消'));
    expect(Prefs().chapterSplitCustomRules, hasLength(1));
    await tap(find.byIcon(Icons.delete_outline));
    await tap(find.widgetWithText(TextButton, '删除'));
    expect(Prefs().chapterSplitCustomRules, isEmpty);
    expect(Prefs().activeChapterSplitRule.id, kDefaultChapterSplitRuleId);
    expect((await EpubOutline.open(book, original, web)).items, same(original));
    expect(find.text('Original'), findsOneWidget);
  });

  testWidgets(
      'a small phone can preview ordinary paragraphs then apply to just this book',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 620));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh', 'CN'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: Scaffold(
          body: Builder(
              builder: (context) => TextButton(
                  onPressed: () => showEpubOutline(
                      context, book, EpubOutline.original(original), web),
                  child: const Text('Open')))),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Original'), findsOneWidget);
    await tester.tap(find.text('分章规则'));
    await tester.pumpAndSettle();
    expect(find.text('第一卷'), findsWidgets);
    expect(find.text('第一章'), findsOneWidget);
    expect((await EpubOutline.open(book, original, web)).items, same(original));
    await tester.ensureVisible(find.text('第一章'));
    await tester.tap(find.text('第一章'));
    await tester.pumpAndSettle();
    expect(find.text('Sample text for chapter'), findsOneWidget);
    expect(web.scripts.last, contains('nextHref'));
    Navigator.of(tester.element(find.byType(AlertDialog))).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect((await EpubOutline.open(book, original, web)).source,
        EpubOutlineSource.rule);
  });
}
