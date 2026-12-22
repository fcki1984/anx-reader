import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/service/book_player/toc_thought.dart';
import 'package:anx_reader/utils/epub_cfi.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:anx_reader/widgets/reading_page/widgets/book_toc.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LocationWeb implements EpubWebViewController {
  final scripts = <String>[];
  @override
  Future<EpubJavaScriptResult> callAsyncJavaScript(
      {required String functionBody}) async {
    scripts.add(functionBody);
    return EpubJavaScriptResult(
        value: functionBody.contains('#b')
            ? 'epubcfi(/6/2!/4/6[b])'
            : 'epubcfi(/6/2!/4/2[a]/1:0)');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final volume = TocItem.fromJson({
    'label': '第一卷',
    'href': null,
    'subitems': [
      {'label': '渡口', 'href': 'part.xhtml#a'},
      {'label': '渡口', 'href': 'part.xhtml#b'},
    ],
  });
  final first = volume.subitems.first;
  final last = volume.subitems.last;

  test(
      'unlinked volume and chapter share a destination but keep separate discussions',
      () async {
    final book = Book.mock().copyWith(lastReadPosition: 'original');
    final web = _LocationWeb();
    final root = TocThought([volume]);
    final a = TocThought([volume, first]);
    final b = TocThought([volume, last]);
    final q = (await root.resolve(book, web))!;
    final qa = (await a.resolve(book, web))!;
    final qb = (await b.resolve(book, web))!;
    expect(q.chapterTitle, '第一卷');
    expect(qa.chapterTitle, '第一卷 · 渡口');
    expect(qa.selectedText, '渡口');
    expect({q.cfi, qa.cfi, qb.cfi}, hasLength(3));
    expect(EpubCfi.bounds(q.cfi!)!.$1, EpubCfi.bounds(qa.cfi!)!.$1);
    expect(EpubCfi.bounds(qb.cfi!)!.$1, [6, 2, 4, 6]);
    expect(TocThought.idOf(qa.cfi!), a.id);
    expect(TocThought.idOf(qb.cfi!), b.id);
    expect((await TocThought([volume, first]).resolve(book, web))?.cfi, qa.cfi);
    expect(book.lastReadPosition, 'original');
    expect(
        web.scripts.every(
            (s) => s.startsWith('return await window.resolveTocLocation(')),
        isTrue);
    expect(
        await TocThought([
          TocItem.fromJson({'label': 'No location'})
        ]).resolve(book, web),
        isNull);
    expect(web.scripts, hasLength(4));
  });

  testWidgets('a discussion tap does not trigger navigation or expansion',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    await t.binding.setSurfaceSize(const Size(320, 600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final events = <String>[];
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
          body: TocItemWidget(
              tocItem: volume,
              depth: 2,
              isExpanded: true,
              isSelected: true,
              showProgress: false,
              progressText: '',
              thoughtCount: 3,
              onToggle: () => events.add('toggle'),
              onTap: () => events.add('go'),
              onThoughts: () => events.add('discussion'))),
    ));
    await t.pumpAndSettle();
    expect(
        find.byTooltip(
            'Discuss this volume or section; its note starts at the first linked child.'),
        findsOneWidget);
    expect(find.text('3'), findsOneWidget);
    await t.tap(find.byIcon(Icons.chat_bubble_outline_rounded));
    expect(events, ['discussion']);
    await t.tap(find.byIcon(Icons.expand_less));
    await t.tap(find.text('第一卷'));
    expect(events, ['discussion', 'toggle', 'go']);
  });
}
