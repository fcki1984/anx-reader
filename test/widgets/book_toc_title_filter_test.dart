import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/providers/book_toc.dart' show bookTocProvider;
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/widgets/reading_page/widgets/book_toc.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('title filtering leaves body results available after clearing',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(tocSearchProvider.notifier).start('river');
    container.read(tocSearchProvider.notifier).addResult(SearchResultModel(
          label: 'Body result chapter',
          cfi: '',
          subitems: [
            SearchResultSubitemModel(
              cfi: 'epubcfi(/6/2!/4/2/1:0)',
              pre: 'the ',
              match: 'river',
              post: ' bends',
            ),
          ],
        ));
    container.read(bookTocProvider.notifier).setToc([
      _item('one', 'Matched chapter title'),
      _item('two', 'Unrelated chapter title'),
    ]);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: BookToc(
            epubPlayerKey: GlobalKey(),
            hideAppBarAndBottomBar: (_) {},
            closeDrawer: () {},
          ),
        ),
      ),
    ));
    container.read(tocSearchProvider.notifier).updateProgress(1.0);
    await tester.pumpAndSettle();
    expect(find.text('Body result chapter'), findsOneWidget);

    await tester.tap(find.text('Body ⌄'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Titles ⌄').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(SearchBar), 'matched');
    await tester.pumpAndSettle();

    expect(find.text('Matched chapter title'), findsOneWidget);
    expect(find.text('Unrelated chapter title'), findsNothing);
    expect(container.read(tocSearchProvider).query, 'river');
    expect(container.read(tocSearchProvider).results, hasLength(1));

    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.text('Body ⌄'), findsOneWidget);
    expect(find.text('Body result chapter'), findsOneWidget);
    expect(find.textContaining('river'), findsOneWidget);
    expect(container.read(tocSearchProvider).query, 'river');
  });
}

TocItem _item(String id, String label) => TocItem(
      id: id,
      href: '$id.xhtml',
      label: label,
      level: 0,
      startPage: 0,
      startPercentage: 0,
      subitems: const [],
    );
