import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_player/reference_position.dart';
import 'package:anx_reader/widgets/reading_page/progress_widget.dart';
import 'package:anx_reader/widgets/reading_page/side_by_side.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });
  testWidgets(
      'fixed pages hide chapter controls and reflowable pages explain layout counts',
      (t) async {
    for (final fixed in [true, false]) {
      await t.pumpWidget(MaterialApp(
          locale: const Locale('zh', 'CN'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(
              body: ReaderProgressBar(
                  chapter: '章',
                  progress: .4,
                  pages: (2, 5),
                  fixedLayout: fixed,
                  onPrevious: fixed ? null : () {},
                  onNext: fixed ? null : () {},
                  onSeek: (_) {}))));
      await t.pumpAndSettle();
      expect(find.byIcon(Icons.skip_next_outlined),
          fixed ? findsNothing : findsOneWidget);
      expect(find.byIcon(Icons.skip_previous_outlined),
          fixed ? findsNothing : findsOneWidget);
      expect(find.textContaining(fixed ? '固定版式' : '本章页数会随字号'), findsOneWidget);
      expect(find.byType(Slider), findsOneWidget);
      expect(t.takeException(), isNull);
    }
  });
  test('reference positions are local, separate and tied to the exact file',
      () async {
    final a = Book.mock()
        .copyWith(lastReadPosition: 'main-cfi', filePath: 'a.epub', md5: 'one');
    final b = a.copyWith(id: 2, filePath: 'b.epub', lastReadPosition: 'b-main');
    await ReferencePosition.save(a, 'A');
    await ReferencePosition.save(b, 'B');
    await ReferencePosition.save(a, '');
    expect(ReferencePosition.read(a), 'A');
    expect(ReferencePosition.read(b), 'B');
    expect(ReferencePosition.read(a.copyWith(md5: 'two')), isNull);
    expect(ReferencePosition.read(b.copyWith(filePath: 'c.epub')), isNull);
    expect(a.lastReadPosition, 'main-cfi');
    expect(b.lastReadPosition, 'b-main');
    expect(
        (await Prefs().buildPrefsBackupMap())
            .keys
            .where((k) => k.startsWith('localReferencePosition.')),
        isEmpty);
  });

  testWidgets('Only Android panes on the bottom edge reserve navigation',
      (t) async {
    t.view.devicePixelRatio = 1;
    t.view.viewPadding = t.view.padding = const FakeViewPadding(bottom: 48);
    addTearDown(t.view.reset);
    for (final wide in [false, true]) {
      t.view.physicalSize = wide ? const Size(800, 360) : const Size(360, 800);
      for (final panelBelow in [false, true]) {
        await t.pumpWidget(MaterialApp(
            home: ReadingPanes(
          primary: const Text('A'),
          reference: const Text('B'),
          panelBelow: panelBelow,
        )));
        double inset(String pane) =>
            MediaQuery.of(t.element(find.text(pane))).viewPadding.bottom;
        expect(inset('A'), wide && !panelBelow ? 48 : 0);
        expect(inset('B'), panelBelow ? 0 : 48);
      }
    }
  });

  testWidgets(
      'panes preserve state on rotation, close and explicit promotion differ',
      (t) async {
    t.view.physicalSize = const Size(360, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final events = <String>[];
    const primary = ValueKey('primary');
    const reference = ValueKey('reference');
    await t.pumpWidget(MaterialApp(
        locale: const Locale('zh', 'CN'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
            body: ReadingPanes(
          onPrimary: () => events.add('first'),
          onReference: () => events.add('second'),
          primary: const ColoredBox(key: primary, color: Colors.amber),
          reference: const ColoredBox(key: reference, color: Colors.blue),
          toolbar: ReferenceToolbar(
              title: '很长的书名' * 12,
              onClose: () => events.add('close'),
              onChange: () => events.add('change'),
              onSearch: () => events.add('search'),
              onContinue: () => events.add('continue'),
              onToc: () => events.add('toc')),
        ))));
    await t.pumpAndSettle();
    final a = find.byKey(primary), b = find.byKey(reference);
    expect(find.text('参考'), findsOneWidget);
    final oldA = t.element(a), oldB = t.element(b);
    expect(t.getBottomLeft(a).dy, lessThan(t.getTopLeft(b).dy));
    await t.tap(a);
    await t.tap(b);
    expect(events, ['first', 'second']);
    t.view.physicalSize = const Size(800, 360);
    await t.pumpAndSettle();
    expect(t.element(a), same(oldA));
    expect(t.element(b), same(oldB));
    expect(t.getTopRight(a).dx, lessThanOrEqualTo(t.getTopLeft(b).dx));
    await t.tap(find.byIcon(Icons.search));
    await t.tap(find.byIcon(Icons.format_list_bulleted));
    await t.tap(find.byIcon(Icons.close));
    expect(events, containsAllInOrder(['search', 'toc', 'close']));
    expect(events, isNot(contains('continue')));
    await t.tap(find.byType(PopupMenuButton<String>));
    await t.pumpAndSettle();
    await t.tap(find.text('从这里继续读'));
    await t.pumpAndSettle();
    expect(events.last, 'continue');
    expect(t.takeException(), isNull);
  });
}
