import 'dart:io';
import 'dart:ui' as ui;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/comic/comic_images.dart';
import 'package:anx_reader/page/book_player/comic/comic_reading_page.dart';
import 'package:anx_reader/providers/book_filters.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

import 'reader_bars_probe.dart';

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
    await t.pump(const Duration(milliseconds: 200));
    await t.pump(const Duration(milliseconds: 140));
    await t.pump();
  }

  testWidgets('Android comic viewport and controls clear navigation once',
      (t) async {
    t.view.viewPadding = t.view.padding = const FakeViewPadding(bottom: 24);
    await open(t, page: 2);
    await tap(t, const Offset(200, 320));
    for (final bottom in [24.0, 48.0]) {
      t.view.viewPadding = t.view.padding = FakeViewPadding(bottom: bottom);
      await t.pumpAndSettle();
      expect(t.getRect(find.byType(InteractiveViewer)),
          Rect.fromLTWH(0, 0, 400, 720 - bottom));
      expect(t.getBottomLeft(find.byType(Slider)).dy,
          lessThanOrEqualTo(720 - bottom));
    }
    expect(events, [(2, 6, 0.0)]);
  });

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
    // A strip can still be decoding other pages behind the open sheet.
    await t.pump();
    await t.pump(const Duration(milliseconds: 450));
    await t.tap(find.text(label));
    await t.pump();
    Navigator.of(t.element(find.byType(ComicSettings))).pop();
    await t.pump();
    await t.pump(const Duration(milliseconds: 450));
  }

  void writeSpread({bool alone = false, bool brokenLast = false}) {
    final wide = img.Image(width: 201, height: 150);
    for (final p in wide) {
      p.setRgb(p.x < 100 ? 255 : 0, p.x == 100 ? 255 : 0, p.x > 100 ? 255 : 0);
    }
    final portrait = img.encodePng(img.Image(width: 70, height: 110));
    final archive = Archive();
    if (!alone) archive.addFile(ArchiveFile.bytes('1.png', portrait));
    archive.addFile(ArchiveFile.bytes('2.png', img.encodePng(wide)));
    if (!alone) {
      archive.addFile(ArchiveFile.bytes('3.png', brokenLast ? [1] : portrait));
    }
    File(book.fileFullPath).writeAsBytesSync(ZipEncoder().encodeBytes(archive));
  }

  testWidgets('wide split can temporarily show the whole scan and keys turn',
      (t) async {
    writeSpread();
    await Prefs().prefs.setString('comicDefaultLayout', 'split');
    await open(t, page: 2);
    await tap(t, const Offset(200, 320));
    await waitFor(
        t, () => find.byTooltip('Show whole image').evaluate().isNotEmpty);
    expect(find.text('2 / 3\nFirst half · saved on this device only'),
        findsOneWidget);
    await t.tap(find.byTooltip('Show whole image'));
    await t.pumpAndSettle();
    expect(find.byTooltip('Show split half'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pump();
    expect(events.last.$1, 2);
    expect(find.text('2 / 3\nSecond half · saved on this device only'),
        findsOneWidget);
    await t.tap(find.byTooltip('Show split half'));
    await t.pumpAndSettle();
    expect(find.byTooltip('Show whole image'), findsOneWidget);
    expect(find.text('2 / 3\nSecond half · saved on this device only'),
        findsOneWidget);
  });

  Future<void> expectHalf(WidgetTester t, {required bool right}) async {
    await t.pumpAndSettle();
    final boundary = t.renderObject<RenderRepaintBoundary>(find
        .ancestor(
            of: find.byType(RawImage), matching: find.byType(RepaintBoundary))
        .first);
    final rgb = await t.runAsync(() async {
      final bitmap = await boundary.toImage();
      try {
        final rgba =
            (await bitmap.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        final center =
            ((bitmap.height ~/ 2) * bitmap.width + bitmap.width ~/ 2) * 4;
        return rgba.buffer.asUint8List(center, 3).toList();
      } finally {
        bitmap.dispose();
      }
    });
    expect(rgb, right ? [0, 0, 255] : [255, 0, 0]);
    final crop = find
        .ancestor(of: find.byType(RawImage), matching: find.byType(ClipRect))
        .first;
    expect(t.getSize(crop).width, closeTo(101, .0001));
  }

  testWidgets('a split spread turns twice without changing the source bookmark',
      (t) async {
    writeSpread();
    final original = File(book.fileFullPath).readAsBytesSync();
    await open(t, page: 2, fraction: .25);
    await tap(t, const Offset(200, 320));
    await changeMode(t, 'Split wide pages');
    await expectHalf(t, right: false);
    expect(find.text('2 / 3\nFirst half · saved on this device only'),
        findsOneWidget);
    final frame = t.widget<RawImage>(find.byType(RawImage)).image;
    await tap(t, const Offset(380, 310));
    await expectHalf(t, right: true);
    expect(t.widget<RawImage>(find.byType(RawImage)).image, same(frame));
    expect(find.text('2 / 3\nSecond half · saved on this device only'),
        findsOneWidget);
    t.view.physicalSize = const Size(720, 340);
    await expectHalf(t, right: true);
    expect(events, [(2, 3, .25)]);
    await t.pumpWidget(const SizedBox());
    events.clear();
    await open(t, page: 2, fraction: .25);
    await expectHalf(t, right: true);
    await t.drag(find.byType(InteractiveViewer), const Offset(-160, 0));
    await waitFor(t, () => events.last.$1 == 3);
    await tap(t, const Offset(15, 310));
    await waitFor(t, () => events.last.$1 == 2);
    await expectHalf(t, right: true);
    await tap(t, const Offset(15, 310));
    await expectHalf(t, right: false);
    await tap(t, const Offset(15, 310));
    await waitFor(t, () => events.last.$1 == 1);
    expect(events, [(2, 3, .25), (3, 3, 0.0), (2, 3, 0.0), (1, 3, 0.0)]);
    expect(File(book.fileFullPath).readAsBytesSync(), original);
  });

  testWidgets('RTL split supports both halves of a single-image volume',
      (t) async {
    writeSpread(alone: true);
    await Prefs().prefs.setString('comicDefaultMode', 'rtl');
    await Prefs().prefs.setString('comicDefaultLayout', 'split');
    await open(t);
    await tap(t, const Offset(200, 320));
    await expectHalf(t, right: true);
    final next = find.widgetWithIcon(IconButton, Icons.chevron_left);
    final prev = find.widgetWithIcon(IconButton, Icons.chevron_right);
    expect(t.widget<IconButton>(prev).onPressed, isNull);
    await t.tap(next);
    await expectHalf(t, right: false);
    expect(t.widget<IconButton>(next).onPressed, isNull);
    expect(t.widget<Slider>(find.byType(Slider)).onChanged, isNull);
    await t.tap(prev);
    await expectHalf(t, right: true);
    await changeMode(t, 'Single page');
    await t.pumpAndSettle();
    expect(t.widget<RawImage>(find.byType(RawImage)).width, 400);
    await changeMode(t, 'Use comic defaults');
    await expectHalf(t, right: true);
    expect(events, [(1, 1, 0.0)]);
  });

  testWidgets(
      'strip, damaged scans and another volume respect the half bookmark',
      (t) async {
    writeSpread(brokenLast: true);
    await Prefs().prefs.setString('comicDefaultLayout', 'split');
    await open(t, page: 2);
    await tap(t, const Offset(380, 310));
    await expectHalf(t, right: true);
    await tap(t, const Offset(200, 320));
    await changeMode(t, 'Vertical');
    await waitFor(
        t,
        () => find
            .byType(CircularProgressIndicator, skipOffstage: false)
            .evaluate()
            .isEmpty);
    expect(
        t
            .widgetList<RawImage>(find.byType(RawImage))
            .singleWhere((v) => v.image?.width == 201)
            .width,
        400);
    await changeMode(t, 'Left to right');
    await expectHalf(t, right: true);
    await tap(t, const Offset(380, 310));
    await waitFor(t,
        () => find.byIcon(Icons.broken_image_outlined).evaluate().isNotEmpty);
    expect(events.last.$1, 2);
    await t.pumpWidget(const SizedBox());
    events.clear();
    await open(t, page: 2, volume: book.copyWith(id: 20));
    await expectHalf(t, right: false);
    await t.pumpWidget(const SizedBox());
    events.clear();
    await open(t, page: 2);
    await expectHalf(t, right: true);
  });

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
    expect(slider.min, 20);
    slider.onChangeEnd!(20);
    await t.pump();
    await t.pump();
    expect(t.widget<RawImage>(find.byType(RawImage).first).width, 80);
    expect(Prefs().prefs.getInt('comicDefaultWidth'), 80);
    await t.tap(find.text('Use comic defaults'));
    await t.pump();
    await t.pump();
    expect(t.widget<RawImage>(find.byType(RawImage).first).width, 320);
    expect(t.takeException(), isNull);
  });

  testWidgets('Comic respects an explicitly visible status bar', (t) async {
    Prefs().saveHideStatusBar(false);
    expect(Prefs().hideStatusBar, isFalse);
    final bars = statusVisibility(t);
    await open(t);
    await t.pumpAndSettle();
    expect(bars, [true]);
  });

  testWidgets('Both Android system edges leave a comic on the same page',
      (t) async {
    t.view.systemGestureInsets = const FakeViewPadding(left: 24, right: 24);
    await open(t, page: 2);
    for (final x in [4.0, 396.0]) {
      await t.dragFrom(Offset(x, 320), Offset(x < 200 ? 160 : -160, 0));
      await t.pumpAndSettle();
      expect(events, [(2, 6, 0.0)]);
    }
    await t.dragFrom(const Offset(370, 320), const Offset(-160, 0));
    await waitFor(t, () => events.last.$1 == 3);
    await tap(t, const Offset(4, 320));
    await waitFor(t, () => events.last.$1 == 2);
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

  testWidgets('a Re:Zero single-image CBZ opens and restores its only page',
      (t) async {
    final archive = Archive()
      ..addFile(ArchiveFile.bytes(
          'Re:Zero/001.png', img.encodePng(img.Image(width: 50, height: 100))));
    File(book.fileFullPath).writeAsBytesSync(ZipEncoder().encodeBytes(archive));
    await open(t);
    await waitFor(t, () => events.isNotEmpty);
    await tap(t, const Offset(200, 320));
    expect(find.text('1 / 1'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    events.clear();
    await open(t, page: 1);
    expect(events, [(1, 1, 0.0)]);
    expect(find.text('1 / 1'), findsNothing);
    expect(find.byType(RawImage), findsOneWidget);
  });

  testWidgets('reopening a mixed CBZ at its saved page keeps that page',
      (t) async {
    await open(t, page: 5);
    expect(events.single, (5, 6, 0.0));
    await t.pumpWidget(const SizedBox());
    events.clear();
    await open(t, page: 5);
    expect(events.single, (5, 6, 0.0));
    expect(find.byType(RawImage), findsOneWidget);
  });

  testWidgets('unreadable file keeps the old position', (t) async {
    File(book.fileFullPath).writeAsBytesSync([1, 2, 3]);
    await open(t, page: 3);
    expect(events, isEmpty);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.byType(BackButton), findsOneWidget);
  });

  void numberedVolume({int widePage = 4, int count = 8, int? broken}) {
    final archive = Archive();
    for (var n = 1; n <= count; n++) {
      final image = img.Image(width: n == widePage ? 160 : 90, height: 120);
      img.fill(image, color: img.ColorRgb8(255, 255, 255));
      img.fillRect(image,
          x1: 10,
          y1: 12,
          x2: image.width - 11,
          y2: 107,
          color: img.ColorRgb8(n * 20, 20, 20));
      img.drawString(image, '$n', font: img.arial24, x: 30, y: 30);
      if (n == 3) image.setPixelRgb(0, 40, 0, 0, 0);
      if (n == 5) img.fill(image, color: img.ColorRgb8(18, 18, 18));
      archive.addFile(ArchiveFile.bytes(
          '$n.png', n == broken ? [1, 2, 3] : img.encodePng(image)));
    }
    File(book.fileFullPath).writeAsBytesSync(ZipEncoder().encodeBytes(archive));
  }

  for (final rtl in [false, true]) {
    testWidgets('last comic spread finishes only after both pages appear, rtl=$rtl',
        (t) async {
      numberedVolume(count: 5, widePage: 0);
      await Prefs().prefs.setString('comicDefaultLayout', 'pair');
      if (rtl) await Prefs().prefs.setString('comicDefaultMode', 'rtl');
      await open(t);
      await tap(t, const Offset(200, 320));
      final next = rtl ? LogicalKeyboardKey.arrowLeft : LogicalKeyboardKey.arrowRight;
      final back = rtl ? LogicalKeyboardKey.arrowRight : LogicalKeyboardKey.arrowLeft;
      final images = find.byType(RawImage);
      await t.sendKeyEvent(next);
      await waitFor(t, () => find.text('2–3 / 5').evaluate().isNotEmpty);
      final gesture = await t.startGesture(const Offset(200, 320));
      await gesture.moveBy(Offset(rtl ? 100 : -100, 0));
      await waitFor(t, () => images.evaluate().length == 4);
      await gesture.cancel();
      await t.pumpAndSettle();
      expect(events, [(1, 5, 0.0), (2, 5, 0.0)]);

      await t.sendKeyEvent(next);
      await waitFor(t, () => find.text('4–5 / 5').evaluate().isNotEmpty);
      expect(images, findsNWidgets(2));
      expect(events.last, (5, 5, 0.0));
      await t.pump();
      expect(t.widget<Slider>(find.byType(Slider)).value, 5);
      final (page, total, fraction) = events.last;
      final point = ComicProgress(page: page, total: total, fraction: fraction);
      final saved = book.copyWith(
          lastReadPosition: point.encode(), readingPercentage: point.percentage);
      expect(shelfStatus(saved), ReadingStatusFilter.finished);
      expect(shelfPercent(saved), 100);
      await t.pumpWidget(const SizedBox());
      events.clear();
      await open(t, page: ComicProgress.parse(saved.lastReadPosition).page);
      await tap(t, const Offset(200, 320));
      expect(find.text('4–5 / 5'), findsOneWidget);
      expect(images, findsNWidgets(2));
      await t.sendKeyEvent(back);
      await waitFor(t, () => find.text('2–3 / 5').evaluate().isNotEmpty);
      expect(events, [(5, 5, 0.0), (3, 5, 0.0)]);
    });
  }

  for (final broken in [false, true]) {
    testWidgets('last comic spread does not count a wide or broken partner, broken=$broken',
        (t) async {
      numberedVolume(count: 5, widePage: 5, broken: broken ? 5 : null);
      await Prefs().prefs.setString('comicDefaultLayout', 'pair');
      await open(t, page: 4, fraction: .25);
      await tap(t, const Offset(200, 320));
      expect(find.text('4 / 5'), findsOneWidget);
      expect(find.byType(RawImage), findsOneWidget);
      expect(events, [(4, 5, .25)]);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await t.pumpAndSettle();
      if (broken) {
        expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
        expect(events, [(4, 5, .25)]);
      } else {
        expect(events.last, (5, 5, 0.0));
      }
    });
  }

  testWidgets(
      'strip to pair, jump, trim and split restores page six second half',
      (t) async {
    numberedVolume(widePage: 6);
    await Prefs().prefs.setString('comicDefaultMode', 'strip');
    await Prefs().prefs.setInt('comicDefaultWidth', 90);
    await Prefs().prefs.setBool('comicDefaultTrim', true);
    await open(t);
    await tap(t, const Offset(200, 320));
    await changeMode(t, 'Left to right');
    await changeMode(t, 'Two pages');
    await tap(t, const Offset(380, 330));
    await changeMode(t, 'Right to left');
    await changeMode(t, 'Left to right');
    t.widget<Slider>(find.byType(Slider)).onChangeEnd!(3);
    await t.pump();
    await waitFor(t, () => events.last.$1 == 3);
    await changeMode(t, 'Single page');
    await changeMode(t, 'Trim white borders');
    await changeMode(t, 'Trim white borders');
    await changeMode(t, 'Split wide pages');
    t.widget<Slider>(find.byType(Slider)).onChangeEnd!(6);
    await t.pump();
    await waitFor(t, () => events.last.$1 == 6);
    await tap(t, const Offset(380, 330));
    await t.tap(find.byIcon(Icons.tune));
    await t.pumpAndSettle();
    Navigator.of(t.element(find.byType(ComicSettings))).pop();
    await t.pumpAndSettle();
    const half = '6 / 8\nSecond half · saved on this device only';
    expect(find.text(half), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    final last = events.last;
    expect(last.$1, 6);
    events.clear();
    await open(t, page: last.$1, fraction: last.$3);
    await tap(t, const Offset(200, 320));
    expect(find.text(half), findsOneWidget);
  });

  testWidgets(
      'paired view keeps the exact source page and never loses a wide scan or tail',
      (t) async {
    numberedVolume();
    await Prefs().prefs.setString('comicDefaultLayout', 'pair');
    await open(t);
    await tap(t, const Offset(200, 340));
    Future<void> check(String range, int anchor, List<int> pages) async {
      await waitFor(
          t,
          () =>
              events.last.$1 == anchor &&
              find.text('$range / 8').evaluate().isNotEmpty);
      final raw = t.widgetList<RawImage>(find.byType(RawImage));
      expect(raw.length, pages.length);
      final scans = await t.runAsync(() async => [
            for (final scan in raw)
              (await scan.image!.toByteData())!
                  .getUint8((55 * scan.image!.width + 21) * 4),
          ]);
      expect(scans, [for (final p in pages) p == 5 ? 18 : p * 20]);
    }

    await check('1', 1, [1]);
    for (final item in [
      ('2–3', 2, [2, 3]),
      ('4', 4, [4]),
      ('5', 5, [5]),
      ('6–7', 6, [6, 7]),
      ('8', 8, [8])
    ]) {
      await tap(t, const Offset(380, 330));
      await check(item.$1, item.$2, item.$3);
    }
    await tap(t, const Offset(12, 340));
    await check('6–7', 7, [6, 7]);
    await changeMode(t, 'Right to left');
    await check('6–7', 7, [7, 6]);
    await tap(t, const Offset(18, 310));
    await check('8', 8, [8]);
    t.widget<Slider>(find.byType(Slider)).onChangeEnd!(3);
    await t.pump();
    await check('2–3', 3, [3, 2]);
    t.view.physicalSize = const Size(720, 400);
    await t.pumpAndSettle();
    await check('2–3', 3, [3, 2]);
    await changeMode(t, 'Single page');
    await check('3', 3, [3]);
    await changeMode(t, 'Two pages');
    await t.pumpWidget(const SizedBox());
    events.clear();
    await open(t, page: 3);
    await tap(t, const Offset(200, 340));
    await check('2–3', 3, [3, 2]);
  });

  testWidgets(
      'optional trim respects edge lettering, dark pages, strip and original file',
      (t) async {
    numberedVolume();
    final bytes = File(book.fileFullPath).readAsBytesSync();
    await open(t, page: 2);
    await tap(t, const Offset(200, 340));
    await changeMode(t, 'Trim white borders');
    Future<void> check(int page, Size? size) async {
      await waitFor(
          t,
          () =>
              find.byType(RawImage).evaluate().isNotEmpty &&
              events.last.$1 == page);
      final crop = find.ancestor(
          of: find.byType(RawImage), matching: find.byType(ClipRect));
      if (size == null) {
        expect(t.widget<RawImage>(find.byType(RawImage)).fit, BoxFit.contain);
      } else {
        expect(t.getSize(crop.first).width, closeTo(size.width, .001));
        expect(t.getSize(crop.first).height, closeTo(size.height, .001));
      }
    }

    await check(2, const Size(74, 100));
    await tap(t, const Offset(385, 340));
    await check(3, const Size(82, 100));
    await tap(t, const Offset(385, 340));
    await check(4, const Size(144, 100));
    await tap(t, const Offset(385, 340));
    await check(5, null);
    await changeMode(t, 'Vertical');
    await waitFor(t, () => find.byType(RawImage).evaluate().length >= 2);
    await waitFor(
        t,
        () => find
            .byType(CircularProgressIndicator, skipOffstage: false)
            .evaluate()
            .isEmpty);
    expect(events.last.$1, 5);
    await changeMode(t, 'Use comic defaults');
    await check(5, null);
    expect(File(book.fileFullPath).readAsBytesSync(), bytes);
  });

  test('decode budget caps tall and high resolution pages without enlarging',
      () {
    expect(ComicImages.targetSize(720, 1280).width, isNull);
    final large = ComicImages.targetSize(4900, 6300);
    expect(large.width! * large.height!, lessThanOrEqualTo(4000000));
    expect(ComicImages.targetSize(100, 30000).height, 8192);
  });

  testWidgets(
      'edge feedback is immediate but only a confirmed single tap turns',
      (t) async {
    await open(t, page: 2);
    const edge = Offset(375, 300);
    final feedback = find.byKey(const ValueKey('comic-pending-turn'));
    final viewer = find.byType(InteractiveViewer);
    double scale() => t
        .widget<InteractiveViewer>(viewer)
        .transformationController!
        .value
        .getMaxScaleOnAxis();
    await t.tapAt(edge);
    await t.pump();
    expect(t.getRect(feedback).right, 400);
    await t.pump(const Duration(milliseconds: 250));
    expect(events.length, 1);
    await t.tapAt(edge);
    await t.pumpAndSettle();
    expect(feedback, findsNothing);
    expect(scale(), 2);
    final image = find.byType(RawImage);
    final before = t.getTopLeft(image).dx;
    await t.drag(viewer, const Offset(130, 0));
    await t.pumpAndSettle();
    expect(t.getTopLeft(image).dx, greaterThan(before));
    expect(events.length, 1);
    await t.tapAt(edge);
    await t.pump(const Duration(milliseconds: 80));
    await t.tapAt(edge);
    await t.pumpAndSettle();
    expect(scale(), 1);
    await t.tapAt(edge);
    await t.pump(const Duration(milliseconds: 70));
    final drag = await t.startGesture(const Offset(150, 300));
    await drag.moveBy(const Offset(50, 0));
    await t.pump(const Duration(milliseconds: 340));
    expect(feedback, findsNothing);
    expect(events.length, 1);
    await drag.cancel();
    await t.pumpAndSettle();
    await t.tapAt(edge);
    await t.pump(const Duration(milliseconds: 299));
    expect(feedback, findsOneWidget);
    expect(events.length, 1);
    await t.pump(const Duration(milliseconds: 1));
    expect(feedback, findsNothing);
    await waitFor(t, () => events.length == 2);
    expect(events.last.$1, 3);
  });

  for (final landscape in [false, true]) {
    testWidgets('Android Back cannot strand a comic turn, landscape=$landscape',
        (t) async {
      t.view.systemGestureInsets = const FakeViewPadding(left: 24, right: 24);
      await open(t, page: 2);
      if (landscape) t.view.physicalSize = const Size(720, 400);
      await t.pumpAndSettle();
      final scans = find.byType(RawImage);
      final original = t.getRect(scans);
      final width = t.view.physicalSize.width;
      final center = original.center;
      final frame = Duration(milliseconds: landscape ? 8 : 16);
      Future<void> check({required int direction, bool cancel = false}) async {
        final before = events.length;
        final drag = await t.startGesture(center);
        await drag.moveBy(Offset(-105.0 * direction, 0));
        await t.pump();
        await waitFor(t, () => scans.evaluate().length == 2);
        if (cancel) {
          await drag.cancel();
        } else {
          await drag.up();
        }
        await t.pump();
        await t.pump(frame);
        final shift = (t.getTopLeft(scans.first) - original.topLeft).dx;
        expect(shift.abs(), inExclusiveRange(0, width));
        expect(events, hasLength(before));

        final edge = await t.startGesture(
            Offset(direction > 0 ? 4 : width - 4, center.dy));
        await edge.moveBy(Offset(60.0 * direction, 0));
        await t.pump(frame);
        final next = (t.getTopLeft(scans.first) - original.topLeft).dx;
        expect(next.abs(), cancel ? lessThan(shift.abs()) : greaterThan(shift.abs()));
        // Android may cancel the touch immediately or after the turn settles.
        if (direction > 0) await edge.cancel();
        await t.pumpAndSettle();
        if (direction < 0) await edge.up();
        await t.pump(const Duration(milliseconds: 350));
        expect(scans, findsOneWidget);
        expect(t.getRect(scans), original);
        expect(events, hasLength(before + (cancel ? 0 : 1)));
      }

      await check(direction: 1);
      await check(direction: -1);
      await check(direction: 1, cancel: true);
      expect(events, [(2, 6, 0.0), (3, 6, 0.0), (2, 6, 0.0)]);
    });
  }

  testWidgets('Android Back held while reduced motion settles a comic turn',
      (t) async {
    final platform = t.binding.platformDispatcher;
    addTearDown(platform.clearAccessibilityFeaturesTestValue);
    t.view.systemGestureInsets = const FakeViewPadding(left: 24);
    await open(t, page: 2);
    final scans = find.byType(RawImage);
    final original = t.getRect(scans);
    final drag = await t.startGesture(original.center);
    await drag.moveBy(const Offset(-100, 0));
    await t.pump();
    await waitFor(t, () => scans.evaluate().length == 2);
    await drag.up();
    await t.pump();
    await t.pump(const Duration(milliseconds: 16));
    final edge = await t.startGesture(const Offset(4, 300));
    platform.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    await t.pumpAndSettle();
    await edge.cancel();
    await t.pumpAndSettle();
    expect(scans, findsOneWidget);
    expect(t.getRect(scans), original);
    expect(events, [(2, 6, 0.0), (3, 6, 0.0)]);
  });

  testWidgets('a held comic gesture cannot turn the next viewport',
      (t) async {
    t.view.systemGestureInsets = const FakeViewPadding(left: 24, right: 24);
    await open(t, page: 2);
    final scans = find.byType(RawImage);
    final drag = await t.startGesture(const Offset(250, 300));
    await drag.moveBy(const Offset(-100, 0));
    await t.pump();
    await waitFor(t, () => scans.evaluate().length == 2);
    t.view.physicalSize = const Size(720, 400);
    await t.pumpAndSettle();
    final rect = t.getRect(scans);
    await drag.moveBy(const Offset(-60, 0));
    await drag.up();
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(t.getRect(scans), rect);
    expect(events, [(2, 6, 0.0)]);
    await t.dragFrom(rect.center, const Offset(-160, 0));
    await waitFor(t, () => events.length == 2);
    expect(events.last.$1, 3);
  });

  testWidgets('a new finger can take over a turn at the displayed offset',
      (t) async {
    await open(t, page: 2);
    final image = t.widget<RawImage>(find.byType(RawImage)).image;
    final page = find
        .byWidgetPredicate((w) => w is RawImage && identical(w.image, image));
    for (final ms in [8, 16]) {
      final gesture = await t.startGesture(const Offset(325, 300));
      await gesture.moveBy(const Offset(-105, 0));
      await t.pump();
      await gesture.up();
      await t.pump();
      await t.pump(Duration(milliseconds: 3 * ms));
      final x = t.getTopLeft(page).dx;
      expect(x, inExclusiveRange(-400, -105));
      final next = await t.startGesture(const Offset(50, 300));
      await t.pump(Duration(milliseconds: ms));
      expect(t.getTopLeft(page).dx, x);
      await next.moveBy(Offset(-x, 0));
      await t.pump(Duration(milliseconds: ms));
      await next.up();
      await t.pumpAndSettle();
      expect(t.getTopLeft(page).dx, closeTo(0, .001));
      expect(events.length, 1);
    }
  });

  testWidgets('RTL drag previews the other split half without saving it early',
      (t) async {
    writeSpread(alone: true);
    await Prefs().prefs.setString('comicDefaultMode', 'rtl');
    await Prefs().prefs.setString('comicDefaultLayout', 'split');
    await open(t);
    await expectHalf(t, right: true);
    final gesture = await t.startGesture(const Offset(90, 300));
    await gesture.moveBy(const Offset(155, 0));
    await t.pump();
    expect(find.byType(RawImage), findsNWidgets(2));
    expect(
        t
            .widgetList<RawImage>(find.byType(RawImage))
            .map((image) => image.image)
            .toSet()
            .length,
        1);
    bool saved() => Prefs()
        .prefs
        .getKeys()
        .any((key) => key.startsWith('localReadingCache.comicSecondHalf.'));
    expect(saved(), isFalse);
    await gesture.up();
    await expectHalf(t, right: false);
    expect(saved(), isTrue);
    expect(events, [(1, 1, 0.0)]);
  });

  testWidgets('RTL pair drag previews both decoded scans in reading order',
      (t) async {
    numberedVolume(widePage: 8);
    await Prefs().prefs.setString('comicDefaultMode', 'rtl');
    await Prefs().prefs.setString('comicDefaultLayout', 'pair');
    await open(t, page: 3);
    final gesture = await t.startGesture(const Offset(100, 300));
    await gesture.moveBy(const Offset(160, 0));
    await t.pump();
    await waitFor(t, () => find.byType(RawImage).evaluate().length == 4);
    final scans = t
        .widgetList<RawImage>(find.byType(RawImage))
        .map((e) => e.image!)
        .toList();
    expect(events.last.$1, 3);
    await gesture.up();
    await waitFor(t, () => events.last.$1 == 4);
    expect(t.widgetList<RawImage>(find.byType(RawImage)).map((e) => e.image),
        scans.skip(2));
    final colors = await t.runAsync(() async => [
          for (final scan in scans.skip(2))
            (await scan.toByteData())!.getUint8((55 * scan.width + 21) * 4),
        ]);
    expect(colors, [18, 80]);
  });

  testWidgets('changing reduced motion settles bars and keeps direct page drag',
      (t) async {
    final platform = t.binding.platformDispatcher;
    addTearDown(platform.clearAccessibilityFeaturesTestValue);
    void reduce(bool value) {
      platform.accessibilityFeaturesTestValue =
          FakeAccessibilityFeatures(disableAnimations: value);
    }

    await open(t, page: 2);
    final image = t.getRect(find.byType(RawImage));
    const center = Offset(200, 320);
    final settings = find.byIcon(Icons.tune);
    await t.tapAt(center);
    await t.pump(const Duration(milliseconds: 200));
    await t.pump(const Duration(milliseconds: 32));
    final partial = t.getCenter(settings).dy;
    expect(partial, lessThan(28));
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    await t.pump(const Duration(milliseconds: 16));
    expect(t.getCenter(settings).dy, lessThan(partial));
    expect(t.getRect(find.byType(RawImage)), image);
    reduce(true);
    await t.pump();
    expect(settings, findsNothing);
    await t.tapAt(center);
    await t.pump(const Duration(milliseconds: 200));
    expect(t.getCenter(settings).dy, 28);
    await t.tapAt(center);
    await t.pump(const Duration(milliseconds: 200));
    expect(settings, findsNothing);
    final finger = await t.startGesture(center);
    await finger.moveBy(const Offset(-100, 0));
    await t.pump();
    expect(t.getTopLeft(find.byType(RawImage).first).dx, -100);
    await finger.cancel();
    await t.pump();
    expect(t.getRect(find.byType(RawImage)), image);
    reduce(false);
    await t.pump();
    await t.tapAt(center);
    await t.pump(const Duration(milliseconds: 200));
    await t.pump(const Duration(milliseconds: 16));
    expect(t.getCenter(settings).dy, lessThan(28));
    await t.pumpAndSettle();
    expect(t.getCenter(settings).dy, 28);
    expect(events.length, 1);

    final turn = await t.startGesture(center);
    await turn.moveBy(const Offset(-160, 0));
    await t.pump();
    await waitFor(t, () => find.byType(RawImage).evaluate().length == 2);
    await turn.up();
    await t.pump();
    await t.pump(const Duration(milliseconds: 24));
    expect(t.getTopLeft(find.byType(RawImage).first).dx, lessThan(-160));
    reduce(true);
    await t.pump();
    await t.pump();
    expect(t.getRect(find.byType(RawImage)), image);
    expect(events, [(2, 6, 0.0), (3, 6, 0.0)]);
  });

  testWidgets('edge tap followed by a pinch at 70 ms never commits the tap',
      (t) async {
    await open(t, page: 2);
    final image = t.widget<RawImage>(find.byType(RawImage)).image;
    await t.tapAt(const Offset(370, 320));
    await t.pump(const Duration(milliseconds: 70));
    final a = await t.startGesture(const Offset(150, 290), pointer: 5);
    final b = await t.startGesture(const Offset(240, 390), pointer: 6);
    await t.pump(const Duration(milliseconds: 30));
    for (var i = 0; i < 5; i++) {
      await a.moveBy(const Offset(-10, -10));
      await b.moveBy(const Offset(10, 10));
      await t.pump(const Duration(milliseconds: 20));
    }
    expect(
        t
            .widget<InteractiveViewer>(find.byType(InteractiveViewer))
            .transformationController!
            .value
            .getMaxScaleOnAxis(),
        greaterThan(1));
    await t.pump(const Duration(milliseconds: 220));
    await a.up();
    await b.up();
    await waitFor(
        t, () => find.byType(InteractiveViewer).evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(events, [(2, 6, 0.0)]);
    expect(t.widget<RawImage>(find.byType(RawImage)).image, same(image));
  });

  testWidgets('drag exposes the neighbour, returns or cancels without writing',
      (t) async {
    await open(t, page: 2, fraction: .3);
    final image = t.widget<RawImage>(find.byType(RawImage)).image;
    Finder current() => find
        .byWidgetPredicate((w) => w is RawImage && identical(w.image, image));
    final start = t.getRect(current());
    for (final ms in [8, 16]) {
      final gesture = await t.startGesture(const Offset(330, 300));
      await gesture.moveBy(const Offset(-70, 0));
      await t.pump(Duration(milliseconds: ms));
      expect(t.getRect(current()), start.shift(const Offset(-70, 0)));
      await gesture.moveBy(const Offset(-120, 0));
      await t.pump(Duration(milliseconds: ms * 3));
      await waitFor(t, () => find.byType(RawImage).evaluate().length == 2);
      expect(t.getRect(current()), start.shift(const Offset(-190, 0)));
      expect(t.getTopLeft(find.byType(RawImage).last).dx, 210);
      if (ms == 8) {
        await gesture.moveBy(const Offset(180, 0));
        await t.pump(Duration(milliseconds: ms));
        expect(t.getRect(current()), start.shift(const Offset(-10, 0)));
        await gesture.up();
      } else {
        await gesture.cancel();
      }
      await t.pumpAndSettle();
      expect(t.getRect(current()), start);
      expect(find.byType(RawImage), findsOneWidget);
      expect(events, [(2, 6, .3)]);
    }
  });

  Future<NavigatorState> shelf(WidgetTester t) async {
    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: const SizedBox()));
    await t.pumpAndSettle();
    return t.state<NavigatorState>(find.byType(Navigator));
  }

  ReaderRoute<void> route({int page = 1, Widget? cover, Book? volume}) =>
      ReaderRoute<void>(
          cover: cover,
          paper: const Color(0xff121715),
          builder: (_) => ComicReadingPage(
              book: volume ?? book,
              initialPage: page,
              onProgress: (page, total, fraction) =>
                  events.add((page, total, fraction))));

  testWidgets(
      'opening paper stays until a scan or an actionable error is ready',
      (t) async {
    final nav = await shelf(t);
    final paper = find.byKey(const ValueKey('reader-opening-paper'));
    for (final mode in ['ltr', 'strip', 'broken', 'unreadable']) {
      if (mode == 'unreadable') File(book.fileFullPath).writeAsBytesSync([1]);
      await Prefs().prefs.setString('comicDefaultMode', mode);
      events.clear();
      nav.push(route(
          page: mode == 'broken' ? 4 : 2,
          cover: mode == 'strip' ? null : const FlutterLogo()));
      await t.pump();
      await t.pump(const Duration(milliseconds: 16));
      expect(paper, findsOneWidget, reason: mode);
      await waitFor(t, () => paper.evaluate().isEmpty);
      if (mode == 'unreadable' || mode == 'broken') {
        expect(
            find.text(mode == 'broken' ? 'Skip page' : 'Retry').hitTestable(),
            findsOneWidget);
        expect(events, isEmpty);
      } else {
        expect(find.byType(RawImage), findsWidgets);
        expect(events.single.$1, 2);
      }
      nav.pop();
      await t.pumpAndSettle();
    }
  });

  testWidgets(
      'leaving during decode cannot reveal or restore bars over a new comic',
      (t) async {
    final nav = await shelf(t);
    final bars = statusVisibility(t);
    nav.push(route(cover: const FlutterLogo()));
    await t.pump();
    await t.pump(const Duration(milliseconds: 220));
    expect(find.byType(ComicReadingPage), findsOneWidget);
    expect(events, isEmpty);
    nav.pop();
    nav.push(route(page: 2, volume: book.copyWith(id: 3)));
    await t.pump();
    await waitFor(t, () => events.isNotEmpty);
    await t.pumpAndSettle();
    expect(bars.last, isFalse);
    expect(events, [(2, 6, 0.0)]);
    expect(find.byType(ComicReadingPage), findsOneWidget);
    nav.pop();
    await t.pumpAndSettle();
    expect(bars.last, isTrue);
  });

  testWidgets('ordinary and predictive back dismiss only the comic toolbar',
      (t) async {
    final nav = await shelf(t);
    nav.push(route());
    await waitFor(t, () => events.isNotEmpty);
    await t.pumpAndSettle();
    final center = t.getCenter(find.byType(InteractiveViewer));
    await tap(t, center);
    final settings = find.byIcon(Icons.tune);
    await t.tap(settings);
    await t.pumpAndSettle();
    expect(find.byType(ComicSettings), findsOneWidget);
    await nav.maybePop();
    await t.pumpAndSettle();
    expect(find.byType(ComicSettings), findsNothing);
    expect(settings, findsOneWidget);
    await nav.maybePop();
    await t.pumpAndSettle();
    expect(settings, findsNothing);
    expect(find.byType(ComicReadingPage), findsOneWidget);
    await tap(t, center);
    final channel = SystemChannels.backGesture;
    Future<dynamic> gesture(String name, [double? progress]) async {
      final result =
          await t.binding.defaultBinaryMessenger.handlePlatformMessage(
              channel.name,
              channel.codec.encodeMethodCall(MethodCall(
                  name,
                  progress == null
                      ? null
                      : {
                          'touchOffset': [1.0, 200.0],
                          'progress': progress,
                          'swipeEdge': 0
                        })),
              null);
      await t.pumpAndSettle();
      return channel.codec.decodeEnvelope(result!);
    }

    for (final cancel in [true, false]) {
      expect(await gesture('startBackGesture', 0), isFalse);
      await gesture('updateBackGestureProgress', .6);
      expect(settings, findsOneWidget);
      await gesture(cancel ? 'cancelBackGesture' : 'commitBackGesture');
      expect(settings, cancel ? findsOneWidget : findsNothing);
      expect(find.byType(ComicReadingPage), findsOneWidget);
    }
    await nav.maybePop();
    await t.pumpAndSettle();
    expect(find.byType(ComicReadingPage), findsNothing);
    expect(events, [(1, 6, 0.0)]);
  });
}
