import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/chapter_split_presets.dart';
import 'package:anx_reader/models/chapter_split_rule.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/service/convert_to_epub/txt/convert_from_txt.dart';
import 'package:anx_reader/service/convert_to_epub/txt/txt_outline.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/widgets/reading_page/widgets/txt_outline_page.dart';
import 'package:archive/archive_io.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book book;
  late File epub;
  late List<TocItem> original;
  const custom = ChapterSplitRule(
    id: 'my-sections',
    name: '小节',
    pattern: r'^第[一二三四]节',
    samples: [],
  );
  const first = '第一节 出发 & <开始>';
  const last = '第三节 终点';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().saveCustomChapterSplitRule(custom);
    final old = documentPath;
    root = await Directory.systemTemp.createTemp('anx-txt-outline');
    documentPath = root.path;
    testTempDirOverride = root;
    addTearDown(() async {
      documentPath = old;
      testTempDirOverride = null;
      await root.delete(recursive: true);
    });
    final txt = File('${root.path}/memoir.txt')
      ..writeAsStringSync(
          '第一章 清晨\r\n$first\r\n过桥\r\n第二节 到站\r\n等车\r\n第二章 午后\r\n$last\r\n抵达');
    // Keep a two-spine import as an older book would have been stored.
    // Following the mixed default can now find sections inside those spines.
    Prefs().selectChapterSplitRule('cn_only_numeric');
    epub = await convertFromTxt(txt);
    Prefs().selectChapterSplitRule(kDefaultChapterSplitRuleId);
    book = Book.mock().copyWith(
      filePath: epub.uri.pathSegments.last,
      lastReadPosition: 'epubcfi(/6/2!/4/10/1:1)',
    );
    original = [
      for (final (i, title) in ['第一章 清晨', '第二章 午后'].indexed)
        TocItem(
          id: '$i',
          href: 'OEBPS/xhtml/$i.xhtml',
          label: title,
          subitems: const [],
          level: 1,
          startPage: 0,
          startPercentage: i * .6,
        ),
    ];
  });

  test(
      'previewing and applying chapter rules preserve book bytes, CFIs and position',
      () async {
    final bytes = await epub.readAsBytes();
    final saved = book.toMap();
    final base = (await TxtOutline.open(book, original))!;
    expect(base.followGlobal, isTrue);
    expect(base.items.map((e) => e.label),
        ['第一章 清晨', first, '第二节 到站', '第二章 午后', last]);
    expect(base.original.map((e) => e.href), original.map((e) => e.href));
    expect(base.at(book.lastReadPosition)?.label, '第二节 到站');
    final next = (await base.preview(book, custom))!;
    expect(next.items.map((e) => e.label), [first, '第二节 到站', last]);
    expect(next.items.map((e) => e.href), [
      'epubcfi(/6/2!/4/4/1:0)',
      'epubcfi(/6/2!/4/8/1:0)',
      'epubcfi(/6/4!/4/4/1:0)',
    ]);
    final zip = ZipDecoder().decodeBytes(bytes);
    for (final entry in next.items) {
      final match =
          RegExp(r'^epubcfi\(/6/(\d+)!/4/(\d+)/1:0\)$').firstMatch(entry.href)!;
      final spine = int.parse(match[1]!) ~/ 2 - 1;
      final block = int.parse(match[2]!) ~/ 2 - 1;
      final body = XmlDocument.parse(
          utf8.decode(zip.findFile('OEBPS/xhtml/$spine.xhtml')!.content));
      expect(
          body.rootElement.childElements
              .elementAt(1)
              .childElements
              .elementAt(block)
              .innerText,
          entry.label);
    }
    expect(next.at(book.lastReadPosition)?.label, '第二节 到站');
    expect(next.at(book.lastReadPosition, offset: -1)?.label, first);
    expect(next.at(book.lastReadPosition, offset: 1)?.label, last);
    expect(next.at('epubcfi(/6/4!/4,/4/1:0,/6/1:1)')?.label, last);
    expect(next.at('epubcfi(/6/2!/4/4,/1:0,/1:8)')?.label, first);
    expect((await TxtOutline.open(book, original))!.followGlobal, isTrue);
    final changed = TxtOutline.changesFor(book).first;
    await next.apply(book);
    expect((await changed).items.first.label, first);
    expect((await TxtOutline.open(book, original))!.items.last.label, last);
    expect(
        (await TxtOutline.open(book.copyWith(id: 5), original))!.followGlobal,
        isTrue);
    expect(
        (await TxtOutline.open(book.copyWith(md5: 'replacement'), original))!
            .followGlobal,
        isTrue);
    expect(
        (await Prefs().buildPrefsBackupMap())
            .keys
            .where((k) => k.startsWith('localTxtOutline.')),
        isEmpty);
    expect(Prefs().activeChapterSplitRule.id, kDefaultChapterSplitRuleId);
    expect(await epub.readAsBytes(), bytes);
    expect(book.toMap(), saved);
  });

  test(
      'global rules follow changes, removed custom rules fall back and unmatched rules are safe',
      () async {
    final base = (await TxtOutline.open(book, original))!;
    final english = findBuiltinChapterSplitRuleById('en_chapter_number')!;
    final noMatch = (await base.preview(book, english))!;
    expect(noMatch.matched, isFalse);
    expect(noMatch.items.map((e) => e.href), original.map((e) => e.href));
    await expectLater(noMatch.apply(book), throwsStateError);
    Prefs().selectChapterSplitRule(custom.id);
    expect((await TxtOutline.open(book, original))!.items.last.label, last);
    await (await base.preview(book, custom))!.apply(book);
    Prefs().selectChapterSplitRule(english.id);
    expect((await TxtOutline.open(book, original))!.items.last.label, last);
    final global = (await base.preview(book, null))!;
    expect(global.followGlobal, isTrue);
    expect(global.matched, isFalse);
    await global.apply(book);
    expect((await TxtOutline.open(book, original))!.followGlobal, isTrue);
    await (await base.preview(book, custom))!.apply(book);
    Prefs().deleteCustomChapterSplitRule(custom.id);
    expect((await TxtOutline.open(book, original))!.followGlobal, isTrue);
  });

  test('mixed short sections on the same page can be navigated in sequence',
      () async {
    final rule = findBuiltinChapterSplitRuleById('cn_sections')!;
    final pattern = rule.buildRegExp();
    expect(pattern.hasMatch('第十回　抵达'), isTrue);
    expect(pattern.hasMatch('第二節 出發'), isTrue);
    expect(pattern.hasMatch('第９篇：归途'), isTrue);
    expect(pattern.hasMatch('请求第二节课假'), isFalse);
    final base = (await TxtOutline.open(book, original))!;
    final preview = (await base.preview(book, rule))!;
    const page = 'epubcfi(/6/2!/4,/4/1:0,/10/1:1)';
    expect(preview.at(page)?.label, first);
    final tapped = preview.items[1].href;
    expect(preview.at(page, preferredHref: tapped)?.label, '第二节 到站');
    expect(preview.at(page, preferredHref: tapped, offset: 1)?.label, last);
    expect(preview.at(page, preferredHref: tapped, offset: -1)?.label, first);
    expect(
        preview
            .at('epubcfi(/6/2!/4,/4/1:0,/6/1:1)', preferredHref: tapped)
            ?.label,
        first);
  });

  test('native EPUBs with matching chapter paths do not acquire a TXT outline',
      () async {
    final zip = ZipDecoder().decodeBytes(await epub.readAsBytes());
    zip.removeFile(zip.findFile('OEBPS/style.css')!);
    await epub.writeAsBytes(ZipEncoder().encode(zip));
    expect(await TxtOutline.open(book, original), isNull);
    expect(await TxtOutline.open(book, []), isNull);
  });

  testWidgets(
      'a small phone can preview real headings, cancel, then apply to this book only',
      (t) async {
    t.view.physicalSize = const Size(320, 700);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final outline = (await t.runAsync(() => TxtOutline.open(book, original)))!;
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh', 'CN'),
      home: Scaffold(
          body: Builder(
              builder: (context) => TextButton(
                    onPressed: () => showTxtOutline(context, book, outline),
                    child: const Text('Open'),
                  ))),
    ));
    await t.pumpAndSettle();
    Future<void> tap(String label) async {
      await t.tap(find.text(label).last);
      await t.pump();
      for (var i = 0; i < 100; i++) {
        if (find.byType(LinearProgressIndicator).evaluate().isEmpty) break;
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await t.pump(const Duration(milliseconds: 20));
      }
      await t.pumpAndSettle();
    }

    Future<void> choose() async {
      await tap('Open');
      expect(find.text('目录预览 · 5'), findsOneWidget);
      await tap('仅本书使用');
      await tap('多语言混合');
      await tap('小节');
      expect(find.text('目录预览 · 3'), findsOneWidget);
      expect(find.text(first), findsOneWidget);
    }

    await choose();
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(
        (await t.runAsync(() => TxtOutline.open(book, original)))!.followGlobal,
        isTrue);
    await choose();
    await tap('应用');
    expect((await t.runAsync(() => TxtOutline.open(book, original)))!.rule.id,
        custom.id);
  });
}
