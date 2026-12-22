import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_bottom_panels.dart';
import '../../integration_test/pdf_fixture.dart';
import '../../integration_test/pdf_rotation.dart';
import '../../integration_test/comic_trim.dart';

class _Wake extends WakelockPlusPlatformInterface {
  @override
  Future<void> toggle({required bool enable}) async {}
  @override
  Future<bool> get enabled async => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-pages');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    wakelockPlusPlatformInstance = _Wake();
    Pdfrx.cacheDirectoryPath = root.path;
    await pdfrxFlutterInitialize();
    await DBHelper().initDB();
    await L10n.delegate.load(const Locale('en'));
  });
  tearDownAll(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });
  testWidgets(
      'a real odd/even preview follows both manual margins and disables trim in spreads',
      (t) async {
    final doc = (await t.runAsync(() async {
      final file = File('${root.path}/pair.pdf');
      await file.writeAsBytes(buildThreePageTestPdf());
      return PdfDocument.openFile(file.path);
    }))!;
    addTearDown(doc.dispose);
    Future<void> show(PdfConfig config) async {
      await t.pumpWidget(MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          home: Scaffold(
              body: PdfFacingSpreadCropPreview(
                  document: doc, currentPage: 2, config: config))));
      for (var i = 0; i < 80; i++) {
        await t
            .runAsync(() => Future.delayed(const Duration(milliseconds: 12)));
        await t.pump(const Duration(milliseconds: 45));
        if (find.byType(RawImage).evaluate().length == 2) break;
      }
      expect(find.byType(RawImage), findsNWidgets(2));
      expect(
          t
              .widgetList<PdfPageView>(find.byType(PdfPageView))
              .map((w) => w.pageNumber),
          [2, 3]);
    }

    const cfg = PdfConfig(
        marginCropMode: PdfMarginCropMode.manual,
        manualCropPercent: .1,
        rightCropPercent: .2);
    await show(cfg);
    final masks = find.descendant(
        of: find.byType(PdfPageView),
        matching: find.byType(FractionallySizedBox));
    expect(
        t
            .widgetList<FractionallySizedBox>(masks)
            .map((w) => (w.widthFactor! * 100).round()),
        [10, 20, 10, 20]);
    await show(cfg.copyWith(viewMode: PdfViewMode.facingPages));
    expect(masks, findsNothing);
    await show(cfg.copyWith(marginCropMode: PdfMarginCropMode.auto));
    for (var i = 0; i < 80 && masks.evaluate().isEmpty; i++) {
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 12)));
      await t.pump(const Duration(milliseconds: 45));
    }
    expect(masks, findsWidgets);
    await show(cfg.copyWith(readingDirection: PdfReadingDirection.rtl));
    expect(t.getCenter(find.text('2')).dx,
        greaterThan(t.getCenter(find.text('3')).dx));
    await t.pumpWidget(const SizedBox.shrink());
  });
  registerPdfRotationTests();
  registerComicTrimTests();
}
