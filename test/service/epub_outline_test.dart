import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/chapter_split_presets.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/service/book_player/epub_outline.dart';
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

  testWidgets(
      'a small phone can preview ordinary paragraphs then apply to just this book',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 620));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh'),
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
    expect(find.text('第一卷'), findsOneWidget);
    expect(find.text('第一章'), findsOneWidget);
    expect((await EpubOutline.open(book, original, web)).items, same(original));
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect((await EpubOutline.open(book, original, web)).source,
        EpubOutlineSource.rule);
  });
}
