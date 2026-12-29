import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:provider/provider.dart' as provider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';
import '../../integration_test/pdf_fixture.dart';

class _Wake extends WakelockPlusPlatformInterface {
  @override
  Future<void> toggle({required bool enable}) async {}
  @override
  Future<bool> get enabled async => false;
}

Future<void> waitForPdf(WidgetTester t, bool Function() check) async {
  for (int i = 0; i < 140; ++i) {
    await t.pump(const Duration(milliseconds: 32));
    if (check()) return;
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 12)));
  }
  fail('PDF did not settle');
}

/// Each reader suite owns its PDFium session, temporary library and async queues.
class PdfMotionFixture {
  late final Directory root;
  late final Book book;

  PdfMotionFixture({String? secondPage, int page = 1}) {
    TestWidgetsFlutterBinding.ensureInitialized();
    setUpAll(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      root = await Directory.systemTemp.createTemp('reader-pdf-motion');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => root.path);
      testDocumentsPathOverride = root.path;
      testCacheDirOverride = root;
      await Directory('${root.path}/databases').create();
      await initBasePath();
      wakelockPlusPlatformInstance = _Wake();
      Pdfrx.cacheDirectoryPath = root.path;
      await pdfrxFlutterInitialize();
      await DBHelper().initDB();
      await L10n.delegate.load(const Locale('en'));
      book = Book.mock().copyWith(
          id: -1,
          filePath: 'file/motion.pdf',
          lastReadPosition: PdfLocator.encodePageCfi(page));
      final file = File(book.fileFullPath);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(buildThreePageTestPdf(secondPage: secondPage));
      book.id = await bookDao.insertBook(book);
      // Indexing opens its own PDFium document. Complete it on the real
      // clock so leaving a widget test cannot strand an open file handle.
      await BookIndex.instance.ensure(book);
    });
    tearDownAll(() async {
      try {
        await PdfPersistenceCoordinator.instance
            .flushAll()
            .timeout(const Duration(seconds: 10));
        await Sync().closeSyncV2StoreForTesting();
        await DBHelper.close();
        for (var attempt = 0; attempt < 30; attempt++) {
          try {
            if (root.existsSync()) {
              await root.delete(recursive: true);
            }
            break;
          } on PathAccessException {
            if (attempt == 29) rethrow;
            await PdfPersistenceCoordinator.instance
                .flushAll()
                .timeout(const Duration(seconds: 10));
            await Sync().closeSyncV2StoreForTesting();
            await DBHelper.close();
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        }
      } finally {
        testDocumentsPathOverride = null;
        testCacheDirOverride = null;
      }
    });
  }

  Future<ValueNotifier<bool>> mountReader(WidgetTester t, Size size) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    t.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(paths, (_) async => root.path);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final reduced = ValueNotifier(false);
    await t.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: provider.ChangeNotifierProvider<Prefs>.value(
            value: Prefs(),
            child: MaterialApp(
              navigatorKey: navigatorKey,
              builder: (context, child) => ValueListenableBuilder<bool>(
                  valueListenable: reduced,
                  builder: (context, disabled, _) => MediaQuery(
                      data: MediaQuery.of(context)
                          .copyWith(disableAnimations: disabled),
                      child: child!)),
              localizationsDelegates: L10n.localizationsDelegates,
              home: const Scaffold(body: Text('shelf')),
            ))));
    await t.pumpAndSettle();
    addTearDown(reduced.dispose);
    return reduced;
  }
}

Future<void> disposePdfReader(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  for (var i = 0; i < 8; i++) {
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await t.pump();
  }
  await drainPdfWrites(t, PdfPersistenceCoordinator.instance);
}

// Keep the last link of the shared save queue in a real async zone so the
// next widget test and tearDownAll can use it after this fake clock is gone.
// While a prior write is in flight, keep driving its widget clock as well.
Future<void> drainPdfWrites(
    WidgetTester t, PdfPersistenceCoordinator coordinator) async {
  PdfFlushResult? result;
  await t.runAsync(() async {
    coordinator.flushAll().then((value) {
      result = value;
    });
  });
  await waitForPdf(t, () => result != null);
  expect(result!.allSucceeded, isTrue);
  expect(coordinator.hasPendingWrites, isFalse);
}
