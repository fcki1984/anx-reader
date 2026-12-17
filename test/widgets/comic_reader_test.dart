import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/comic/comic_images.dart';
import 'package:anx_reader/page/book_player/comic/comic_reading_page.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory temp;
  final events = <(int, int, double)>[];
  final book = Book.mock().copyWith(filePath: 'book.cbz', title: 'Sea');
  setUp(() async {
    events.clear();
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    temp = Directory.systemTemp.createTempSync('anx_comic_reader');
    final previous = documentPath;
    documentPath = temp.path;
    addTearDown(() {
      documentPath = previous;
      temp.deleteSync(recursive: true);
    });
    final archive = Archive();
    for (var i = 1; i <= 6; i++) {
      final bytes = i == 4
          ? [1, 2, 3]
          : img.encodePng(img.Image(width: 50, height: 100 + 10 * i));
      archive.addFile(ArchiveFile.bytes('$i.png', bytes));
    }
    File(book.fileFullPath).writeAsBytesSync(ZipEncoder().encodeBytes(archive));
  });

  // Real archive I/O, isolates and engine image decoding run outside FakeAsync.
  Future<void> waitFor(WidgetTester t, bool Function() ready) async {
    for (var i = 0; i < 200 && !ready(); i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 30));
    }
    expect(ready(), isTrue);
  }

  Future<void> open(WidgetTester t,
      {int page = 1, double fraction = 0, Book? volume}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(400, 720);
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: ComicReadingPage(
        book: volume ?? book,
        initialPage: page,
        initialFraction: fraction,
        onProgress: (page, total, fraction) =>
            events.add((page, total, fraction)),
      ),
    ));
    await waitFor(
        t,
        () =>
            events.isNotEmpty ||
            find.byIcon(Icons.broken_image_outlined).evaluate().isNotEmpty);
  }

  Future<void> tap(WidgetTester t, Offset position) async {
    await t.tapAt(position);
    await t.pump(const Duration(milliseconds: 340));
    await t.pump();
  }

  testWidgets('toolbar, slider preview and settings reuse the comic viewport',
      (t) async {
    await open(t, page: 2);
    await t.pumpAndSettle();
    final viewer = find.byType(InteractiveViewer);
    final image = find.byType(RawImage);
    final original = t.widget<RawImage>(image);
    final viewport = t.widget<InteractiveViewer>(viewer);
    final rebuilt = <String>[];
    void check(String step) {
      expect(t.widget<RawImage>(image).image, same(original.image));
      if (!identical(t.widget<InteractiveViewer>(viewer), viewport)) {
        rebuilt.add(step);
      }
    }

    await tap(t, const Offset(200, 320));
    check('show');
    final slider = t.widget<Slider>(find.byType(Slider));
    slider.onChanged!(5);
    await t.pump();
    expect(find.text('5 / 6'), findsOneWidget);
    check('preview');
    slider.onChangeEnd!(2);
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.tune));
    await t.pumpAndSettle();
    check('settings');
    Navigator.of(t.element(find.byType(ComicSettings))).pop();
    await t.pumpAndSettle();
    await tap(t, const Offset(200, 320));
    check('hide');
    expect(events, [(2, 6, 0.0)]);
    expect(rebuilt, isEmpty);
  });

  testWidgets('toolbar responds at 200 ms and a held second tap only zooms',
      (t) async {
    await open(t);
    const center = Offset(200, 320);
    final settings = find.byIcon(Icons.tune);
    for (final expected in [findsOneWidget, findsNothing]) {
      await t.tapAt(center);
      await t.pump(const Duration(milliseconds: 200));
      expect(settings, expected);
    }
    await t.tapAt(center);
    await t.pump(const Duration(milliseconds: 180));
    final next = await t.startGesture(center);
    await t.pump(const Duration(milliseconds: 80));
    expect(settings, findsNothing);
    await next.up();
    await t.pump(const Duration(milliseconds: 350));
    expect(settings, findsNothing);
    expect(
        t
            .widget<InteractiveViewer>(find.byType(InteractiveViewer))
            .transformationController!
            .value
            .getMaxScaleOnAxis(),
        2);
    expect(events, [(1, 6, 0.0)]);
  });

  Future<void> changeMode(WidgetTester t, String label) async {
    expect(find.text(label), findsNothing);
    await t.tap(find.byIcon(Icons.tune));
    await t.pumpAndSettle();
    await t.tap(find.text(label));
    await t.pump();
    Navigator.of(t.element(find.byType(ComicSettings))).pop();
    await t.pump();
    await t.pump(const Duration(milliseconds: 450));
  }

  testWidgets(
      'slider previews and validates numeric page jumps inside safe area',
      (t) async {
    t.view.padding = const FakeViewPadding(top: 32, bottom: 24);
    await open(t, page: 2);
    final image = t.getRect(find.byType(RawImage));
    await tap(t, const Offset(200, 320));
    expect(t.getRect(find.byType(RawImage)), image);
    expect(t.getTopLeft(find.byIcon(Icons.tune)).dy, greaterThanOrEqualTo(32));
    final slider = find.byType(Slider);
    final number = find.text('2 / 6');
    expect(t.getCenter(number).dy, t.getCenter(slider).dy);
    expect(t.getBottomRight(number).dy, lessThan(720 - 24));
    expect(
        t.widget<Slider>(slider).semanticFormatterCallback!(2), 'Page 2 of 6');
    final gesture = await t.startGesture(t.getCenter(slider));
    await gesture.moveTo(t.getRect(slider).centerRight);
    await t.pump();
    expect(find.text('6 / 6'), findsOneWidget);
    expect(events.single.$1, 2);
    await gesture.up();
    await waitFor(t, () => events.last.$1 == 6);
    await t.tap(find.text('6 / 6'));
    await t.pumpAndSettle();
    final field = find.byType(TextFormField);
    for (final value in ['', '0', '7', '1.2', 'abc']) {
      await t.enterText(field, value);
      await t.tap(find.byType(FilledButton));
      await t.pumpAndSettle();
      expect(field, findsOneWidget);
      expect(events.last.$1, 6);
    }
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(events.last.$1, 6);
    await t.tap(find.text('6 / 6'));
    await t.pumpAndSettle();
    await t.enterText(field, '1');
    await t.testTextInput.receiveAction(TextInputAction.go);
    await waitFor(t, () => events.last.$1 == 1);
    expect(events.map((e) => e.$1), [2, 6, 1]);
  });

  testWidgets('paged opening and mode switches preserve a synced strip offset',
      (t) async {
    await open(t, page: 2, fraction: .563);
    expect(events.single, (2, 6, .563));
    await tap(t, const Offset(200, 360));
    await changeMode(t, 'Vertical');
    await t.pump();
    await waitFor(
        t,
        () => find
            .byType(CircularProgressIndicator, skipOffstage: false)
            .evaluate()
            .isEmpty);
    await t.pumpAndSettle();
    final image = t.getRect(find.byType(RawImage).first);
    final top = t.getTopLeft(find.byType(InteractiveViewer)).dy;
    expect((top - image.top) / image.height, closeTo(.563, .001));
    expect(events.last.$3, closeTo(.563, .001));
    await changeMode(t, 'Right to left');
    await t.pumpAndSettle();
    expect(events.last.$3, closeTo(.563, .001));
    await tap(t, const Offset(20, 320));
    await waitFor(t, () => events.last.$1 == 3);
    expect(events.last, (3, 6, 0.0));
  });

  testWidgets('strip width follows defaults until this volume overrides them',
      (t) async {
    await Prefs().prefs.setString('comicDefaultMode', 'strip');
    await Prefs().prefs.setInt('comicDefaultWidth', 80);
    await open(t);
    expect(t.widget<RawImage>(find.byType(RawImage).first).width, 320);
    await tap(t, const Offset(200, 340));
    await t.tap(find.byIcon(Icons.tune));
    await t.pump();
    await t.pump(const Duration(milliseconds: 450));
    final slider = t.widget<Slider>(find.descendant(
        of: find.byType(ComicSettings), matching: find.byType(Slider)));
    slider.onChangeEnd!(65);
    await t.pump();
    await t.pump();
    expect(t.widget<RawImage>(find.byType(RawImage).first).width, 260);
    expect(Prefs().prefs.getInt('comicDefaultWidth'), 80);
    await t.tap(find.text('Use comic defaults'));
    await t.pump();
    await t.pump();
    expect(t.widget<RawImage>(find.byType(RawImage).first).width, 320);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'immersive paged reading, reverse direction and remember per volume',
      (t) async {
    await open(t);
    expect(events.last, (1, 6, 0.0));
    expect(find.byType(Slider), findsNothing);
    await tap(t, const Offset(375, 360));
    await waitFor(t, () => events.last.$1 == 2);
    await tap(t, const Offset(200, 360));
    expect(find.textContaining('2 / 6'), findsOneWidget);
    await changeMode(t, 'Right to left');
    await t.pumpAndSettle();
    expect(
        Directionality.of(t.element(find.byType(Slider))), TextDirection.rtl);
    await tap(t, const Offset(20, 320));
    await waitFor(t, () => events.last.$1 == 3);
    await t.pumpWidget(const SizedBox());
    events.clear();
    await open(t, page: 2);
    await tap(t, const Offset(20, 300));
    await waitFor(t, () => events.last.$1 == 3);
    await t.pumpWidget(const SizedBox());
    events.clear();
    await open(t, volume: book.copyWith(id: 2));
    await tap(t, const Offset(375, 360));
    await waitFor(t, () => events.last.$1 == 2);
  });

  testWidgets(
      'double tap and pinch to zoom, pan stays on the page, swipe turns once',
      (t) async {
    await open(t, page: 2);
    final viewer = find.byType(InteractiveViewer);
    double scale() => t
        .widget<InteractiveViewer>(viewer)
        .transformationController!
        .value
        .getMaxScaleOnAxis();
    Future<void> twice() async {
      await t.tapAt(const Offset(200, 320));
      await t.pump(const Duration(milliseconds: 60));
      await t.tapAt(const Offset(200, 320));
      await t.pumpAndSettle();
    }

    await twice();
    expect(scale(), 2);
    final zoomed = t.getRect(find.byType(RawImage));
    for (var i = 0; i < 2; i++) {
      await tap(t, const Offset(200, 320));
      if (i == 0) {
        await t.tap(find.text('2 / 6'));
        await t.pumpAndSettle();
        await t.tap(find.byType(FilledButton));
        await t.pumpAndSettle();
      }
      expect(scale(), 2);
      expect(t.getRect(find.byType(RawImage)), zoomed);
    }
    await t.drag(viewer, const Offset(-180, 0));
    await t.pumpAndSettle();
    expect(events.single.$1, 2);
    await twice();
    expect(scale(), 1);
    final a = await t.startGesture(const Offset(140, 310));
    final b = await t.startGesture(const Offset(260, 310));
    for (var i = 0; i < 5; i++) {
      await a.moveBy(const Offset(-15, 0));
      await b.moveBy(const Offset(15, 0));
      await t.pump(const Duration(milliseconds: 15));
    }
    await a.up();
    await b.up();
    await t.pumpAndSettle();
    expect(scale(), greaterThan(1.2));
    expect(events.single.$1, 2);
    await twice();
    await t.drag(viewer, const Offset(-150, 0));
    await waitFor(t, () => events.last.$1 == 3);
    expect(events.length, 2);
  });

  testWidgets(
      'bad page can be skipped and slider jumps without reporting bad page',
      (t) async {
    await open(t, page: 4);
    expect(events, isEmpty);
    await t.tap(find.text('Skip page'));
    await waitFor(t, () => events.isNotEmpty);
    expect(events.single.$1, 5);
    await tap(t, const Offset(200, 360));
    final slider = find.byType(Slider);
    await t.dragFrom(t.getCenter(slider), const Offset(-200, 0));
    await waitFor(t, () => events.last.$1 == 1);
    expect(events.map((e) => e.$1), [5, 1]);
  });

  testWidgets('strip tracks normalized position across rotation and reopen',
      (t) async {
    await open(t, page: 2);
    await tap(t, const Offset(200, 360));
    await changeMode(t, 'Vertical');
    await t.pump();
    await tap(t, const Offset(200, 300));
    await t.dragFrom(const Offset(200, 480), const Offset(0, -270));
    await waitFor(t, () => events.last.$3 > 0.15);
    await waitFor(
        t,
        () => find
            .byType(CircularProgressIndicator, skipOffstage: false)
            .evaluate()
            .isEmpty);
    await t.pumpAndSettle();
    final offset = events.last.$3;
    final stripImage = t.getRect(find.byType(RawImage).first);
    for (var i = 0; i < 2; i++) {
      await tap(t, const Offset(200, 320));
      expect(t.getRect(find.byType(RawImage).first), stripImage);
      expect(events.last.$3, offset);
    }
    expect(events.last.$1, 2);
    t.view.physicalSize = const Size(720, 400);
    await t.pump();
    await waitFor(
        t,
        () => find
            .byType(CircularProgressIndicator, skipOffstage: false)
            .evaluate()
            .isEmpty);
    await t.pumpAndSettle();
    expect(events.last.$3, closeTo(offset, .003));
    await t.pumpWidget(const SizedBox());
    events.clear();
    await open(t, page: 2, fraction: offset);
    expect(events.single.$3, closeTo(offset, .003));
    await t.dragFrom(const Offset(200, 640), const Offset(0, -550));
    await t.pump();
    await t.dragFrom(const Offset(200, 600), const Offset(0, -260));
    await waitFor(t, () => events.last.$1 == 3);
  });

  testWidgets(
      'single page stays readable in landscape with navigation disabled',
      (t) async {
    final archive = Archive()
      ..addFile(ArchiveFile.bytes(
          'only.png', img.encodePng(img.Image(width: 350, height: 100))));
    File(book.fileFullPath).writeAsBytesSync(ZipEncoder().encodeBytes(archive));
    await open(t, page: 10);
    t.view.physicalSize = const Size(720, 340);
    await t.pumpAndSettle();
    expect(t.widget<RawImage>(find.byType(RawImage)).fit, BoxFit.contain);
    await tap(t, const Offset(360, 170));
    expect(
        t
            .widget<TextButton>(find.widgetWithText(TextButton, '1 / 1'))
            .onPressed,
        isNull);
    expect(t.widget<Slider>(find.byType(Slider)).onChanged, isNull);
    await tap(t, const Offset(705, 160));
    expect(events, [(1, 1, 0.0)]);
  });

  testWidgets('unreadable file keeps the old position', (t) async {
    File(book.fileFullPath).writeAsBytesSync([1, 2, 3]);
    await open(t, page: 3);
    expect(events, isEmpty);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.byType(BackButton), findsOneWidget);
  });

  test('decode budget caps tall and high resolution pages without enlarging',
      () {
    expect(ComicImages.targetSize(720, 1280).width, isNull);
    final large = ComicImages.targetSize(4900, 6300);
    expect(large.width! * large.height!, lessThanOrEqualTo(4000000));
    expect(ComicImages.targetSize(100, 30000).height, 8192);
  });
}
