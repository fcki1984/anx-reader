import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/service/search/search_engine.dart';
import 'package:anx_reader/widgets/context_menu/context_menu.dart';
import 'package:anx_reader/widgets/context_menu/selection_scope.dart';
import 'package:anx_reader/widgets/reading_page/side_by_side.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

/// Exercise the selection route and nested platform view on an actual Android
/// WebView. Keep the fixture entirely on loopback, including the search engine.
void registerSelectionPaneTest() {
  testWidgets('Search opens in the selection card above two WebViews',
      (t) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final queries = <String>[];
    server.listen((request) {
      final query = request.uri.queryParameters['q'];
      if (query != null) queries.add(query);
      request.response.headers.contentType = ContentType.html;
      request.response.write('<p>Local results</p>');
      request.response.close();
    });
    final prefs = Prefs();
    final engine = prefs.selectedSearchEngineId;
    final engines = prefs.customSearchEngines;
    addTearDown(() async {
      prefs.customSearchEngines = engines;
      prefs.selectedSearchEngineId = engine;
      await server.close(force: true);
    });
    prefs.addCustomSearchEngine(SearchEngine(
        id: 'test-local',
        name: 'Local',
        urlTemplate: 'http://127.0.0.1:${server.port}/?q={query}'));
    prefs.selectedSearchEngineId = 'test-local';
    const quote = AiReadingQuoteContext(
        selectedText: 'only this text', cfi: 'manual', bookId: -17);
    Widget page() => InAppWebView(
        initialData: InAppWebViewInitialData(data: '<p>Sample page</p>'));
    await t.pumpWidget(MaterialApp(
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: Scaffold(
            body: ReadingPanes(
          primary: page(),
          reference: Stack(fit: StackFit.expand, children: [
            page(),
            LayoutBuilder(
                builder: (_, size) => SelectionPopup(
                      viewport: Offset.zero & size.biggest,
                      bounds: const Rect.fromLTRB(.1, .2, .6, .3),
                      quote: quote,
                      selection: ReadingSelection(quote, (_, __) async => null),
                      onClose: () => fail('Selection dismissed during search'),
                    )),
          ]),
        ))));
    await t.pump(const Duration(milliseconds: 600));
    final card = find.byKey(const ValueKey('selection-card'));
    final more = find.byKey(const ValueKey('selection-more'));
    await t.tap(more);
    await t.pump(const Duration(milliseconds: 300));
    final action =
        find.descendant(of: card, matching: find.byIcon(Icons.search));
    expect(action, findsOneWidget);
    expect(queries, isEmpty);
    await t.tap(action);
    for (var i = 0; i < 80 && queries.isEmpty; i++) {
      await t.pump(const Duration(milliseconds: 200));
    }
    expect(queries, contains(quote.selectedText));
    expect(find.descendant(of: card, matching: find.byType(InAppWebView)),
        findsOneWidget);
    await t.tap(find.byIcon(Icons.keyboard_arrow_up_rounded));
    await t.pump(const Duration(milliseconds: 300));
    expect(card, findsOneWidget);
    expect(find.byType(InAppWebView), findsNWidgets(2));
    await t.pumpWidget(const SizedBox.shrink());
    debugPrint('Android WebView: PASS selection and nested search');
  });
}
