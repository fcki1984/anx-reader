import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/bookshelf/book_bottom_sheet.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Picker extends FilePicker {
  _Picker(this.file);
  final File file;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async =>
      FilePickerResult([
        PlatformFile(
            path: file.path,
            name: file.uri.pathSegments.last,
            size: file.lengthSync())
      ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book book;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('book-replace-confirm-');
    testDocumentsPathOverride = root.path;
    await initBasePath();
    await Directory('${root.path}/databases').create();
    final db = await DBHelper().initDB();
    await db.insert('tb_notes', {'book_id': 1, 'type': 'underline'});
    await db.insert('tb_notes', {'book_id': 1, 'type': 'bookmark'});
    await db.insert('tb_notes', {'book_id': 1, 'type': 'review'});
    book = Book.mock().copyWith(filePath: 'file/story.epub', md5: 'original');
    await File(book.fileFullPath).writeAsString('original');
  });
  tearDown(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    await root.delete(recursive: true);
  });

  testWidgets('missing original shows book, destination and size before upload',
      (t) async {
    t.view.physicalSize = const Size(320, 600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    bool? approved;
    await t.pumpWidget(MaterialApp(
        locale: const Locale('zh', 'CN'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                      child: const Text('Release'),
                      onPressed: () async {
                        approved = await showDialog<bool>(
                            context: context,
                            builder: (context) => const ReleaseUploadDialog(
                                title: '海底两万里',
                                size: '135.20 MB',
                                destination:
                                    'https://example.test/…/anx/data/file/'));
                      },
                    )))));
    await t.pumpAndSettle();
    final tr = L10n.of(t.element(find.text('Release')));
    for (final accept in [false, true]) {
      await t.tap(find.text('Release'));
      await t.pumpAndSettle();
      expect(find.text('海底两万里'), findsOneWidget);
      expect(find.text('135.20 MB'), findsOneWidget);
      expect(find.textContaining('https://example.test'), findsOneWidget);
      await t
          .tap(find.text(accept ? tr.releaseUploadConfirm : tr.commonCancel));
      await t.pumpAndSettle();
      expect(approved, accept);
    }
  });

  testWidgets(
      'replacement confirms local changes, then detects a new sync before the next selection',
      (t) async {
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh', 'CN'),
      home: Scaffold(body: BookBottomSheet(book: book)),
    )));
    Future<void> waitFor(Finder finder) async {
      for (var i = 0; i < 80 && finder.evaluate().isEmpty; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await t.pump(const Duration(milliseconds: 50));
      }
      await t.pumpAndSettle();
      expect(finder, findsOneWidget);
    }

    await waitFor(find.byType(BookBottomSheet));
    final l = L10n.of(t.element(find.byType(BookBottomSheet)));
    for (final shared in [false, true]) {
      final picked = File('${root.path}/revision.${shared ? "pdf" : "epub"}')
        ..writeAsStringSync('revision');
      FilePicker.platform = _Picker(picked);
      if (shared) {
        await t.runAsync(() async {
          final meta = SyncMetaStore();
          try {
            await meta.rememberSharedBooks(['md5:original']);
          } finally {
            await meta.close();
          }
        });
      }
      await t.tap(find.byIcon(Icons.more_vert));
      await t.pumpAndSettle();
      await t.tap(find.text(l.bookBottomSheetReplaceFile));
      await waitFor(find.byType(AlertDialog));
      expect(find.text(l.bookBottomSheetReplaceAsCopy),
          shared ? findsOneWidget : findsNothing);
      expect(find.text(l.bookBottomSheetReplaceInPlace),
          shared ? findsNothing : findsOneWidget);
      expect(find.text(l.bookBottomSheetReplaceResetProgress),
          shared ? findsOneWidget : findsNothing);
      expect(find.text(l.bookBottomSheetReplaceKeepProgress),
          shared ? findsNothing : findsOneWidget);
      expect(find.text(l.bookBottomSheetReplaceWarning), findsOneWidget);
      expect(find.text(l.replaceAnnotationCount(2)), findsOneWidget);
      expect(find.text(l.replaceDifferentFile), findsOneWidget);
      expect(find.textContaining(shared ? 'PDF ·' : 'EPUB ·'),
          shared ? findsOneWidget : findsNWidgets(2));
      final channel = SystemChannels.backGesture;
      Future<void> send(String event) async {
        final response =
            await t.binding.defaultBinaryMessenger.handlePlatformMessage(
                channel.name,
                channel.codec.encodeMethodCall(MethodCall(event, {
                  'touchOffset': [1.0, 200.0],
                  'progress': 0.0,
                  'swipeEdge': 0,
                })),
                null);
        if (event == 'startBackGesture') {
          // A modal dialog keeps its page from taking over the gesture.
          expect(channel.codec.decodeEnvelope(response!), isFalse);
        }
        await t.pumpAndSettle();
      }

      await send('startBackGesture');
      await send('cancelBackGesture');
      expect(find.byType(AlertDialog), findsOneWidget);
      if (shared) {
        await send('startBackGesture');
        await send('commitBackGesture');
      } else {
        await t.binding.handlePopRoute();
      }
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(BookBottomSheet), findsOneWidget);
      expect(File(book.fileFullPath).readAsStringSync(), 'original');

      await t.tap(find.byIcon(Icons.more_vert));
      await t.pumpAndSettle();
      await t.tap(find.text(l.bookBottomSheetReplaceFile));
      await waitFor(find.byType(AlertDialog));
      await t.tap(find.text(l.commonCancel));
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(File(book.fileFullPath).readAsStringSync(), 'original');
      expect(picked.readAsStringSync(), 'revision');
      expect(getFileDir().listSync(), hasLength(1));
    }
    await t.pumpWidget(const SizedBox.shrink());
    expect(t.takeException(), isNull);
  });
}
