import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/tag.dart';
import 'package:anx_reader/page/home_page.dart';
import 'package:anx_reader/page/home_page/bookshelf_page.dart';
import 'package:anx_reader/page/onboarding_screen.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/tags.dart';
import 'package:anx_reader/service/initialization_check.dart';
import 'package:anx_reader/service/receive_file/receive_share.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/load_default_font.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:archive/archive.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart' as app;
import 'package:share_handler/share_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Shares extends ShareHandlerPlatform {
  final initial = Completer<SharedMedia?>();
  final stream = StreamController<SharedMedia>.broadcast(sync: true);
  int resets = 0;

  @override
  Future<SharedMedia?> getInitialSharedMedia() => initial.future;
  @override
  Stream<SharedMedia> get sharedMediaStream => stream.stream;
  @override
  Future<void> resetInitialSharedMedia() async => resets++;
}

class _Books extends BookList {
  @override
  Future<List<List<Book>>> build() async => [];
  @override
  Future<void> refresh() async {}
}

class _Tags extends TagList {
  @override
  Future<List<Tag>> build() async => [];
}

class _Windows extends WindowsWebView {
  final readyForImport = Completer<bool>();
  @override
  Future<bool> prepare(BuildContext context, {bool startup = false}) =>
      readyForImport.future;
}

SharedMedia _media(List<File> files) => SharedMedia(attachments: [
      null,
      for (final file in files)
        SharedAttachment(path: file.path, type: SharedAttachmentType.file),
    ]);

Future<void> _wait(WidgetTester t, bool Function() ready) async {
  for (var i = 0; i < 200; i++) {
    await t.pump(const Duration(milliseconds: 50));
    if (ready()) return;
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
  }
  fail('No expected change. Visible labels: '
      '${t.widgetList<Text>(find.byType(Text)).map((item) => item.data).toList()}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Directory stage;
  late WidgetRef ref;
  late L10n l;
  late _Shares shares;
  late _Windows windows;

  File source(String name) => File(p.join(root.path, name))
    ..createSync(recursive: true)
    ..writeAsStringSync(name);

  setUp(() async {
    LibraryWorkspace.simulateRestart();
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().lastShowUpdate = DateTime.now();
    root = await Directory.systemTemp.createTemp('anx-native-entry-');
    stage = Directory(p.join(root.path, 'stage'))..createSync();
    testTempDirOverride = stage;
    testDocumentsPathOverride = root.path;
    Directory(p.join(root.path, 'databases')).createSync();
    await initBasePath();
    File(p.join(getFontDir().path, defaultFontName)).createSync();
    await DBHelper().initDB();
    final previous = WindowsWebView.current;
    windows = _Windows();
    WindowsWebView.current = windows;
    addTearDown(() async {
      WindowsWebView.current = previous;
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testTempDirOverride = null;
      LibraryWorkspace.simulateRestart();
      await root.delete(recursive: true);
    });
  });

  Future<void> mount(WidgetTester t, {Widget? page}) async {
    final original = ShareHandlerPlatform.instance;
    shares = _Shares();
    ShareHandlerPlatform.instance = shares;
    addTearDown(() async {
      ShareHandlerPlatform.instance = original;
      await shares.stream.close();
    });
    await t.pumpWidget(ProviderScope(
      overrides: [
        bookListProvider.overrideWith(_Books.new),
        tagListProvider.overrideWith(_Tags.new),
      ],
      child: app.ChangeNotifierProvider.value(
        value: Prefs(),
        child: MaterialApp(
          navigatorKey: navigatorKey,
          locale: const Locale('en'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Consumer(builder: (context, current, _) {
            ref = current;
            l = L10n.of(context);
            return page ?? const Scaffold(body: Text('Shelf'));
          }),
        ),
      ),
    ));
    await t.pumpAndSettle();
  }

  void drop(WidgetTester t, File file) {
    t.widget<DropTarget>(find.byType(DropTarget)).onDragDone!(DropDoneDetails(
      files: [DropItemFile(file.path)],
      localPosition: Offset.zero,
      globalPosition: Offset.zero,
    ));
  }

  Future<void> openCloud() async {
    final raw = await SharedPreferences.getInstance();
    await raw.setString('__anxLibrary.next', 'a' * 64);
    LibraryWorkspace.simulateRestart();
    LibraryWorkspace.open(raw);
    expect(LibraryWorkspace.cloud, isTrue);
  }

  test(
      'launch arguments keep existing regular books in order and ignore non-files',
      () async {
    final a = source('a/一 本.EPUB');
    final b = source('b/一 本.EPUB');
    final c = source('c.CbZ');
    final folder = Directory(p.join(root.path, 'folder.pdf'))..createSync();
    final result = await launchBookFiles([
      '',
      '--open',
      '--path=${c.path}',
      'https://example.test/a.epub',
      a.uri.toString(),
      'content://reader/a.epub',
      '\x00bad.epub',
      folder.path,
      source('text.exe').path,
      p.join(root.path, 'missing.epub'),
      b.path,
      a.path,
      b.path,
      p.join(b.parent.path, '.', p.basename(b.path)),
      c.path,
    ]);
    expect(result.map((file) => file.path), [b.path, a.path, c.path]);
    expect(a.readAsStringSync(), 'a/一 本.EPUB');
  });

  testWidgets(
      'a first launch waits for onboarding, offers one import and respects Cancel',
      (t) async {
    await t.runAsync(InitializationCheck.init);
    final file = source('first.epub');
    windows.readyForImport.complete(true);
    await mount(t, page: HomePage(launchArguments: [file.path, file.path]));
    expect(find.byType(OnboardingScreen), findsOneWidget);
    expect(stage.listSync(), isEmpty);
    await t.tap(find.text(l.onboardingSkip));
    await _wait(
        t, () => find.text(l.importImportNBooks(1)).evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(find.text('first.epub'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
    await t.tap(find.text(l.commonCancel));
    await _wait(t, () => stage.listSync().isEmpty);
    await t.pumpAndSettle();
    Prefs().eInkMode = !Prefs().eInkMode;
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(BookshelfPage), findsOneWidget);
    expect(file.readAsStringSync(), 'first.epub');
    expect(await t.runAsync(bookDao.selectNotDeleteBooks), isEmpty);
  });

  testWidgets(
      'a Windows launch waits for the profile and imports only after confirmation',
      (t) async {
    await mount(t);
    final page = img.encodePng(img.Image(width: 20, height: 30));
    final bytes = ZipEncoder()
        .encodeBytes(Archive()..addFile(ArchiveFile.bytes('1.png', page)));
    final file = source('volume.cbz')..writeAsBytesSync(bytes);
    startHomeServices(ref,
        platform: AnxPlatformEnum.windows, launchArguments: [file.path]);
    await t.pump();
    expect(find.byType(AlertDialog), findsNothing);
    expect(stage.listSync(), isEmpty);
    windows.readyForImport.complete(true);
    await _wait(
        t, () => find.text(l.importImportNBooks(1)).evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(await t.runAsync(bookDao.selectNotDeleteBooks), isEmpty);
    await t.tap(find.text(l.importImportNBooks(1)));
    await _wait(t, () => stage.listSync().isEmpty);
    AnxToast.fToast.removeQueuedCustomToasts();
    await t.pumpAndSettle();
    final book = (await t.runAsync(bookDao.selectNotDeleteBooks))!.single;
    expect(book.title, 'volume');
    expect(File(book.fileFullPath).readAsBytesSync(), bytes);
    expect(file.readAsBytesSync(), bytes);
  });

  testWidgets(
      'a Windows launch awaiting startup cannot follow a library switch',
      (t) async {
    await mount(t);
    final file = source('late.cbz');
    startHomeServices(ref,
        platform: AnxPlatformEnum.windows, launchArguments: [file.path]);
    await LibraryWorkspace.scheduleLocal();
    windows.readyForImport.complete(true);
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(stage.listSync(), isEmpty);
    expect(file.readAsStringSync(), 'late.cbz');
  });

  testWidgets(
      'a local drop can be cancelled and a switch during staging releases copies',
      (t) async {
    await mount(t, page: const HomeNavigation());
    final file = source('drop.epub');
    drop(t, file);
    await _wait(
        t, () => find.text(l.importImportNBooks(1)).evaluate().isNotEmpty);
    await t.pumpAndSettle();
    await t.tap(find.text(l.commonCancel));
    await _wait(t, () => stage.listSync().isEmpty);
    await t.pumpAndSettle();
    // Begin a change before the copy's first async return.
    var done = false;
    unawaited(importLocalBookSelection(
            ref, [(path: file.path, name: 'drop.epub')],
            stage: true)
        .whenComplete(() => done = true));
    expect(LibraryWorkspace.beginChange(busy: false), isTrue);
    await _wait(t, () => done);
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(stage.listSync(), isEmpty);
    expect(file.readAsStringSync(), 'drop.epub');
  });

  testWidgets(
      'default share, launch and drop never import into a cloud workspace',
      (t) async {
    await openCloud();
    await mount(t, page: const HomeNavigation());
    final file = source('wrong-library.epub');
    final sub = receiveShareIntent(ref);
    shares.initial.complete(_media([file]));
    shares.stream.add(_media([file]));
    drop(t, file);
    startHomeServices(ref,
        platform: AnxPlatformEnum.linux, launchArguments: [file.path]);
    await t.pumpAndSettle();
    unawaited(sub.cancel());
    expect(shares.resets, 1);
    expect(find.byType(AlertDialog), findsNothing);
    expect(stage.listSync(), isEmpty);
    expect(file.readAsStringSync(), 'wrong-library.epub');
    expect(await t.runAsync(bookDao.selectNotDeleteBooks), isEmpty);
  });

  testWidgets(
      'cloud shares are ordered, deduplicated and can be shared again after dismissal',
      (t) async {
    await openCloud();
    await mount(t);
    final a = source('first.pdf');
    final b = source('second.pdf');
    final first = Completer<void>();
    final received = <List<String>>[];
    final sub = receiveShareIntent(ref, onFiles: (files) async {
      received.add(files.map((file) => file.path).toList());
      if (received.length == 1) await first.future;
    });
    shares.stream.add(_media([b, a, a]));
    shares.stream.add(_media([a, b]));
    shares.stream.add(_media([b]));
    await t.pump();
    expect(received, [
      [b.path, a.path]
    ]);
    first.complete();
    await t.pump();
    shares.initial.complete(_media([a, b]));
    await t.pump();
    expect(shares.resets, 1);
    expect(received, [
      [b.path, a.path],
      [b.path]
    ]);
    shares.stream.add(_media([a, b]));
    await t.pump();
    expect(received.last, [a.path, b.path]);
    expect(received, hasLength(3));
    unawaited(sub.cancel());
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('a share received while choosing a library is never replayed',
      (t) async {
    await mount(t);
    final file = source('paused.epub');
    final sub = receiveShareIntent(ref);
    expect(LibraryWorkspace.beginChange(busy: false), isTrue);
    shares.initial.complete(_media([file]));
    shares.stream.add(_media([file]));
    await t.pump();
    LibraryWorkspace.finishChange();
    await t.pumpAndSettle();
    expect(shares.resets, 1);
    expect(find.byType(AlertDialog), findsNothing);
    shares.stream.add(_media([file]));
    await _wait(
        t, () => find.text(l.importImportNBooks(1)).evaluate().isNotEmpty);
    await t.pumpAndSettle();
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    unawaited(sub.cancel());
    expect(file.readAsStringSync(), 'paused.epub');
  });

  testWidgets(
      'a late initial intent cannot replay a share rejected during the switch',
      (t) async {
    await openCloud();
    await mount(t);
    final file = source('late-initial.epub');
    final delivered = <String>[];
    final sub = receiveShareIntent(ref, onFiles: (files) async {
      delivered.add(files.single.path);
    });
    expect(LibraryWorkspace.beginChange(busy: false), isTrue);
    shares.stream.add(_media([file]));
    await t.pump();
    LibraryWorkspace.finishChange();
    shares.initial.complete(_media([file]));
    await t.pump();
    unawaited(sub.cancel());
    expect(shares.resets, 1);
    expect(delivered, isEmpty);
  });

  for (final cancel in [true, false]) {
    testWidgets(
        'late share and queued batch stop after ${cancel ? 'cancel' : 'switch'}',
        (t) async {
      await openCloud();
      await mount(t);
      final a = source('active.pdf');
      final b = source('queued.pdf');
      final first = Completer<void>();
      final received = <String>[];
      final sub = receiveShareIntent(ref, onFiles: (files) async {
        received.add(files.single.path);
        await first.future;
      });
      shares.stream.add(_media([a]));
      shares.stream.add(_media([b]));
      await t.pump();
      if (cancel) {
        unawaited(sub.cancel());
      } else {
        await LibraryWorkspace.scheduleLocal();
      }
      shares.initial.complete(_media([source('late.pdf')]));
      first.complete();
      await t.pumpAndSettle();
      expect(received, [a.path]);
      unawaited(sub.cancel());
      expect(shares.stream.hasListener, isFalse);
      expect(b.readAsStringSync(), 'queued.pdf');
    });
  }
}
