import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/bgimg_fit.dart';
import 'package:anx_reader/enums/bgimg_theme_mode.dart';
import 'package:anx_reader/enums/bgimg_type.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:anx_reader/models/reading_image.dart';
import 'package:anx_reader/models/reading_paper.dart';
import 'package:anx_reader/providers/bgimg.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:anx_reader/widgets/reading_page/widgets/bgimg_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Images extends Bgimg {
  @override
  build() => [
        ReadingPaper.plain,
        ReadingPaper.plain.copyWith(
            type: BgimgType.assets,
            path: 'assets/images/bgimg/bg1.jpg',
            nightPath: 'assets/images/bgimg/bg6.jpg'),
      ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Prefs prefs;
  final day = ReadTheme(
      id: 5,
      backgroundColor: 'fffefefe',
      textColor: 'ff101010',
      backgroundImagePath: '');
  final night = ReadTheme(
      id: 12,
      backgroundColor: 'ff111111',
      textColor: 'ffcccccc',
      backgroundImagePath: '');
  final themes = [day, night];

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'readTheme': day.toJson(),
      'bookshelfListView': true,
      'autoAdjustReadingTheme': true,
    });
    prefs = Prefs();
    await prefs.initPrefs();
  });

  test('legacy pairs, local images and layout survive app palette changes',
      () async {
    final local = ReadingPaper.plain.copyWith(
        type: BgimgType.localFile,
        path: 'mine.jpg',
        nightPath: 'mine_night.jpg',
        blur: 2,
        opacity: .8);
    prefs.bgimg = local;
    await prefs.saveThemeToPrefs(ReaderPalette.violet.seed);
    expect(prefs.effectiveReadTheme(true, themes).id, 12);
    expect(prefs.effectiveReadTheme(false, themes).id, 5);
    expect(prefs.bgimg, local);
    expect(prefs.effectiveReadTheme(true, []).id, 5);
    prefs.selectCustomColors(night);
    expect(prefs.effectiveReadTheme(false, themes).id, 12);
    expect(prefs.autoAdjustReadingTheme, isFalse);
    expect(prefs.bgimg, local);
    expect(prefs.bookshelfListView, isTrue);
  });

  test(
      'matched papers follow seed and brightness, fixed paper retains both colors and image mode',
      () async {
    prefs.selectPaper(ReadingPaper.match(prefs.themeColor),
        dark: false, automatic: true);
    expect(prefs.effectiveReadTheme(true, themes).textColor, 'ffdceadf');
    prefs.bgimg = prefs.bgimg.copyWith(blur: 3, opacity: .75);
    await prefs.saveThemeToPrefs(ReaderPalette.amber.seed);
    expect(prefs.bgimg.path, endsWith('paper_amber.jpg'));
    expect(prefs.bgimg.nightPath, endsWith('paper_amber_night.jpg'));
    expect(prefs.bgimg.blur, 3);
    expect(prefs.effectiveReadTheme(false, themes).backgroundColor, 'fff9f0d7');
    await prefs.saveThemeToPrefs(0xff442299);
    expect(prefs.bgimg.type, BgimgType.none);
    expect(prefs.effectiveReadTheme(true, themes).textColor,
        isNot(prefs.effectiveReadTheme(false, themes).textColor));
    prefs.selectPaper(ReadingPaper.fixed(ReaderPalette.sea),
        dark: true, automatic: false);
    await prefs.saveThemeToPrefs(ReaderPalette.pine.seed);
    expect(prefs.bgimg.nightPath, endsWith('paper_sea_night.jpg'));
    expect(prefs.bgimg.selectedMode, BgimgThemeMode.night);
    expect(prefs.effectiveReadTheme(false, themes).backgroundColor, 'ff10262a');
    expect(prefs.effectiveReadTheme(true, themes).textColor, 'ffd6ebed');
    prefs.selectCustomColors(day);
    expect(prefs.bgimg.type, BgimgType.none);
    expect(prefs.readingPaper, isNull);
  });

  test('six papers keep distinct readable ink and inline translations', () {
    for (final dark in [false, true]) {
      final inks = <int>{};
      for (final p in ReaderPalette.values) {
        final pair = p.readingColors(dark);
        inks.add(pair.text);
        final paper = Color(pair.paper), text = Color(pair.text);
        double contrast(Color a, Color b) {
          final values = [a.computeLuminance(), b.computeLuminance()]..sort();
          return (values.last + .05) / (values.first + .05);
        }

        expect(contrast(paper, text), greaterThanOrEqualTo(9.23));
        // The inline translation colors in Foliate are mixed in sRGB.
        expect(
            contrast(
                Color.lerp(paper, text, .08)!, Color.lerp(paper, text, .88)!),
            greaterThanOrEqualTo(5.39));
      }
      expect(inks.length, 6);
    }
  });

  test('background selections adapt to the image and shade uneven photos',
      () async {
    final image = ReadingPaper.plain.copyWith(
        type: BgimgType.assets,
        path: 'assets/images/bgimg/bg1.jpg',
        nightPath: 'assets/images/bgimg/bg6.jpg');
    expect((await ReadingImage.match(image, false)).palette, ReaderPalette.sea);
    expect(
        (await ReadingImage.match(image, true)).palette, ReaderPalette.indigo);
    final cream = Uint8List.fromList([255, 243, 200, 255]);
    final mixed = Uint8List.fromList([...cream, 0, 0, 0, 255]);
    final bright = ReadingImage.fromPixels(cream, false);
    expect(bright.palette, ReaderPalette.amber);
    expect(ReadingImage.fromPixels(mixed, false).opacity,
        lessThan(bright.opacity));
    expect(
        ReadingImage.fromPixels(cream, true).opacity, lessThan(bright.opacity));
  });

  test('manual image pairs are local and remembered separately by file',
      () async {
    final image = ReadingPaper.plain.copyWith(
        type: BgimgType.localFile, path: 'me.jpg', nightPath: 'me_night.jpg');
    prefs.bgimg = image;
    prefs.selectCustomColors(day);
    prefs.bgimg = image.copyWith(selectedMode: BgimgThemeMode.night);
    prefs.selectCustomColors(night);
    expect(prefs.imageColorId('me.jpg'), 5);
    expect(prefs.imageColorId('me_night.jpg'), 12);
    expect(prefs.imageColorId('other.jpg'), isNull);
    final backup = await prefs.buildPrefsBackupMap();
    expect(
        backup.keys.where((k) => k.startsWith('localReadingImage.')), isEmpty);
  });

  test('all built-in papers have day and night assets', () async {
    for (final p in ReaderPalette.values) {
      final image = ReadingPaper.fixed(p).texture;
      for (final path in [image.path, image.nightPath!]) {
        expect((await rootBundle.load(path)).lengthInBytes, greaterThan(1024));
      }
    }
  });

  testWidgets(
      'background manager supports 320px and undoing only image effects',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ProviderScope(
        overrides: [bgimgProvider.overrideWith(_Images.new)],
        child: MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('en'),
          home: Scaffold(
              body: Align(
                  alignment: Alignment.bottomCenter,
                  child:
                      IntrinsicHeight(child: BgimgSelector(themes: themes)))),
        )));
    Future<void> tap(Finder f) async {
      await tester.ensureVisible(f);
      await tester.pumpAndSettle();
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    await tester.pumpAndSettle();
    await tap(find.text('Amber'));
    expect(prefs.readingPaper?.id, 'amber');
    await tap(find.text('Night'));
    expect(prefs.effectiveReadTheme(false, themes).backgroundColor, 'ff292114');
    await tap(find.byType(Switch));
    expect(prefs.bgimg.type, BgimgType.none);
    expect(prefs.paperIsDark(false), isTrue);
    await tap(find.byType(Switch));
    prefs.bgimg = prefs.bgimg.copyWith(blur: 3, opacity: .45);
    prefs.bgimgFit = BgimgFitEnum.stretch;
    await tester.pumpAndSettle();
    await tap(find.byTooltip('Reset image settings'));
    expect(prefs.bgimg.blur, 0);
    expect(prefs.bgimg.opacity, 1);
    expect(prefs.bgimgFit, BgimgFitEnum.cover);
    await tap(find.text('Undo'));
    expect(prefs.bgimgFit, BgimgFitEnum.stretch);
    expect(prefs.bgimg.opacity, .45);
    expect(prefs.bgimg.blur, 3);
    expect(prefs.bgimg.selectedMode, BgimgThemeMode.night);
    final photo = find.byWidgetPredicate((w) =>
        w is Image &&
        w.image is AssetImage &&
        (w.image as AssetImage).assetName.endsWith('bg1.jpg'));
    await tester.scrollUntilVisible(photo, 180,
        scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(photo);
    await tester.pumpAndSettle();
    await tester.tapAt(tester.getCenter(photo) - const Offset(70, 0));
    await tester.pumpAndSettle();
    expect(prefs.readingPaper?.id, 'sea');
    expect(prefs.readTheme.textColor, 'ff163e44');
    await tester.ensureVisible(photo);
    await tester.pumpAndSettle();
    await tester.tapAt(tester.getCenter(photo) + const Offset(70, 0));
    await tester.pumpAndSettle();
    expect(prefs.readingPaper?.id, 'indigo');
    expect(prefs.readTheme.textColor, 'ffdce6fc');
    expect(prefs.bgimg.selectedMode, BgimgThemeMode.night);
    expect(tester.takeException(), isNull);
  });
}
