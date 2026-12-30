import 'dart:async';
import 'dart:io';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/online/online_file_intake.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:share_handler/share_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Client extends CloudSyncClient {
  _Client({super.generation = 'v1'})
      : super(
            baseUrl: 'https://cloud.example.test',
            token: 'private-test-token',
            deviceId: 'native',
            libraryId: 'library-a',
            useCertificateTrust: false);

  final files = <File>[];
  final tokens = <CancelToken>[];
  Future<Map<String, dynamic>> Function(File file)? send;

  @override
  Future<Map<String, dynamic>> me({CancelToken? cancelToken}) async => {
        'libraryId': libraryId,
        'generation': generation,
        'deviceId': deviceId,
        'latestSeq': 0,
      };

  @override
  Future<Map<String, dynamic>> importBook(File file,
      {ProgressCallback? onProgress, CancelToken? cancelToken}) async {
    files.add(file);
    tokens.add(cancelToken!);
    onProgress?.call(1, 2);
    if (send != null) return send!(file);
    return {'bookKey': 'id'};
  }
}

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

SharedMedia _media(File file) => SharedMedia(attachments: [
      SharedAttachment(path: file.path, type: SharedAttachmentType.file),
    ]);

class _Cache extends PathProviderPlatform {
  _Cache(this.root);
  final Directory root;
  @override
  Future<String?> getTemporaryPath() async => root.path;
}

class _Picker extends FilePicker {
  final result = Completer<FilePickerResult?>();
  int calls = 0;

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
  }) {
    calls++;
    expect(allowMultiple, isTrue);
    expect(withData, isFalse);
    return result.future;
  }

  void choose(File file, {String? name}) {
    result.complete(FilePickerResult([
      PlatformFile(
          path: file.path,
          name: name ?? p.basename(file.path),
          size: file.lengthSync())
    ]));
  }
}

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
  late _Client client;
  late _Picker picker;
  late _Shares shares;
  late OnlineConnection connection;
  late StateSetter redraw;
  late L10n l;
  late bool online;
  late int refreshed;
  late List<bool> picking;
  late List<Object> errors;

  File source(String name) => File(p.join(root.path, name))
    ..createSync(recursive: true)
    ..writeAsStringSync('synthetic');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('online-intake-');
    testTempDirOverride = root;
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance =
        _Cache(Directory(p.join(root.path, 'cache'))..createSync());
    online = true;
    refreshed = 0;
    picking = [];
    errors = [];
    client = _Client();
    LibraryWorkspace.simulateRestart();
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud(client.config);
    LibraryWorkspace.simulateRestart();
    LibraryWorkspace.open(await SharedPreferences.getInstance());
    expect(LibraryWorkspace.owns(client.config), isTrue);
    addTearDown(() async {
      client.close();
      LibraryWorkspace.simulateRestart();
      PathProviderPlatform.instance = previous;
      testTempDirOverride = null;
      await root.delete(recursive: true);
    });
  });

  Future<void> mount(WidgetTester t,
      {List<String> args = const [], bool android = false}) async {
    final original = ShareHandlerPlatform.instance;
    shares = _Shares();
    ShareHandlerPlatform.instance = shares;
    picker = _Picker();
    FilePicker.platform = picker;
    connection = OnlineConnection(client, interval: Duration.zero);
    expect(await connection.connect(), isTrue);
    addTearDown(() async {
      connection.dispose();
      ShareHandlerPlatform.instance = original;
      await shares.stream.close();
    });
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: StatefulBuilder(builder: (context, update) {
          l = L10n.of(context);
          redraw = update;
          return OnlineFileIntake(
            client: client,
            connection: connection,
            online: online,
            onImported: () async {
              refreshed++;
            },
            onPicking: picking.add,
            onError: errors.add,
            launchArguments: args,
            libraryLabel: 'Library A',
            platform:
                android ? AnxPlatformEnum.android : AnxPlatformEnum.windows,
            child: Scaffold(
              body: Builder(
                  builder: (context) => TextButton(
                        onPressed: () =>
                            OnlineFileIntake.of(context).pickFiles(),
                        child: const Text('Pick'),
                      )),
            ),
          );
        }),
      ),
    ));
    await t.pumpAndSettle();
  }

  void drop(WidgetTester t, List<File> files) {
    t.widget<DropTarget>(find.byType(DropTarget)).onDragDone!(DropDoneDetails(
      files: [for (final file in files) DropItemFile(file.path)],
      localPosition: Offset.zero,
      globalPosition: Offset.zero,
    ));
  }

  Future<void> dialog(WidgetTester t) async {
    await _wait(t, () => find.text(l.onlineImportTarget).evaluate().isNotEmpty);
    await t.pumpAndSettle();
  }

  Future<void> confirm(WidgetTester t, int count) async {
    await t.tap(find.text(l.importImportNBooks(count)));
    await t.pump();
  }

  testWidgets(
      'Windows launch confirms the destination and consumes arguments once',
      (t) async {
    final a = source('a.EPUB');
    final b = source('b.fb2.zip');
    final other = source('other.zip');
    await mount(t, args: [
      a.path,
      a.path,
      'https://example.test/a.epub',
      other.path,
      b.path
    ]);
    await dialog(t);
    expect(find.text('Library A\n${client.baseUrl}'), findsOneWidget);
    expect(find.textContaining(client.token), findsNothing);
    expect(find.text('a.EPUB'), findsOneWidget);
    expect(find.text('b.fb2.zip'), findsOneWidget);
    expect(find.text('other.zip'), findsNothing);
    expect(find.text(l.importImportNBooks(2)), findsOneWidget);
    expect(client.files, isEmpty);
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    redraw(() => online = false);
    await t.pump();
    redraw(() => online = true);
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(client.files, isEmpty);
    expect(refreshed, 0);
    expect(a.readAsStringSync(), 'synthetic');
    expect(b.readAsStringSync(), 'synthetic');
  });

  testWidgets(
      'Windows drop skips bad files, recognizes duplicates and repaired originals',
      (t) async {
    final a = source('a.epub');
    final b = source('b.pdf');
    client.send = (file) async => {
          'bookKey': 'id',
          if (file.path == a.path) 'alreadyExists': true else 'repaired': true,
        };
    await mount(t);
    drop(t, [
      a,
      b,
      a,
      File(p.join(root.path, 'missing.epub')),
      source('notes.exe')
    ]);
    await dialog(t);
    expect(find.text(l.cloudCopyMissing), findsOneWidget);
    expect(find.text('notes.exe'), findsOneWidget);
    await confirm(t, 2);
    await t.pumpAndSettle();
    expect(client.files.map((file) => file.path), [a.path, b.path]);
    expect(find.text(l.cloudCopyDuplicate), findsOneWidget);
    expect(find.text(l.onlineImportRepaired), findsOneWidget);
    expect(refreshed, 1);
    await t.tap(find.text(l.commonOk));
    await t.pumpAndSettle();
    expect(refreshed, 1);
    expect(errors, isEmpty);
    expect(a.existsSync() && b.existsSync(), isTrue);
  });

  testWidgets(
      'same-frame disconnect cancels a batch even after a fast reconnect',
      (t) async {
    final first = source('first.epub');
    final second = source('second.pdf');
    final sent = Completer<Map<String, dynamic>>();
    client.send = (_) => sent.future;
    await mount(t);
    drop(t, [first, second]);
    await dialog(t);
    await confirm(t, 2);
    await t.pump();
    expect(
        t
            .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator))
            .value,
        0.5);
    connection.disconnect();
    expect(client.tokens.single.isCancelled, isTrue);
    expect(await connection.connect(), isTrue);
    sent.complete({'bookKey': 'old'});
    await t.pumpAndSettle();
    expect(client.files.single.path, first.path);
    expect(find.byType(AlertDialog), findsNothing);
    expect(refreshed, 0);
    expect(errors, isEmpty);
    expect(first.existsSync() && second.existsSync(), isTrue);
  });

  testWidgets('switching in flight cancels the request and ignores its result',
      (t) async {
    final original = source('one.epub');
    final response = Completer<Map<String, dynamic>>();
    client.send = (_) => response.future;
    await mount(t, args: [original.path]);
    await dialog(t);
    await confirm(t, 1);
    expect(client.tokens.single.isCancelled, isFalse);
    await LibraryWorkspace.scheduleLocal();
    expect(client.tokens.single.isCancelled, isTrue);
    response.complete({'bookKey': 'late'});
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(refreshed, 0);
    expect(errors, isEmpty);
    expect(original.readAsStringSync(), 'synthetic');
  });

  testWidgets(
      'a client from another generation cannot receive this library’s files',
      (t) async {
    client.close();
    client = _Client(generation: 'changed');
    final original = source('one.epub');
    await mount(t, args: [original.path]);
    await t.tap(find.text('Pick'));
    drop(t, [original]);
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text(l.onlineImportUnavailable), findsOneWidget);
    expect(picker.calls, 0);
    expect(client.files, isEmpty);
  });

  testWidgets(
      'an empty local file is rejected without disconnecting the cloud library',
      (t) async {
    final empty = source('empty.epub')..writeAsBytesSync([]);
    await mount(t);
    drop(t, [empty]);
    await dialog(t);
    expect(find.text(l.importReadFailed), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
    await t.tap(find.text(l.commonOk));
    await t.pumpAndSettle();
    expect(client.files, isEmpty);
    expect(connection.online, isTrue);
    expect(errors, isEmpty);
    expect(refreshed, 0);
  });

  testWidgets('a switch dismisses confirmation and prevents later selections',
      (t) async {
    final a = source('one.epub');
    await mount(t);
    drop(t, [a]);
    await dialog(t);
    await LibraryWorkspace.scheduleLocal();
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await t.tap(find.text('Pick'));
    drop(t, [a]);
    await t.pumpAndSettle();
    expect(picker.calls, 0);
    expect(client.files, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    expect(a.existsSync(), isTrue);
  });

  testWidgets(
      'an offline launch and offline drop are never replayed on reconnect',
      (t) async {
    final a = source('off.epub');
    online = false;
    await mount(t, args: [a.path]);
    drop(t, [a]);
    await t.pumpAndSettle();
    expect(find.text(l.onlineImportUnavailable), findsOneWidget);
    redraw(() => online = true);
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(client.files, isEmpty);
  });

  testWidgets('offline Android startup never replays late or cached intents',
      (t) async {
    final initial = source('cache/initial.epub');
    final second = source('cache/offline.pdf');
    online = false;
    await mount(t, android: true);
    shares.stream.add(_media(second));
    redraw(() => online = true);
    await t.pump();
    shares.initial.complete(_media(initial));
    await _wait(t, () => !initial.existsSync() && !second.existsSync());
    expect(shares.resets, 1);
    expect(find.byType(AlertDialog), findsNothing);
    expect(client.files, isEmpty);
    expect(refreshed, 0);
  });

  testWidgets(
      'Android share is single-use, queued and initial deliveries cannot cross visits',
      (t) async {
    final a = source('a.epub');
    final b = source('b.pdf');
    await mount(t, android: true);
    shares.stream.add(_media(a));
    shares.stream.add(_media(a));
    shares.stream.add(_media(b));
    await dialog(t);
    expect(find.text('a.epub'), findsOneWidget);
    expect(find.text('b.pdf'), findsNothing);
    connection.disconnect();
    expect(await connection.connect(), isTrue);
    shares.initial.complete(_media(a));
    await t.pumpAndSettle();
    expect(shares.resets, 1);
    expect(find.byType(AlertDialog), findsNothing);
    expect(client.files, isEmpty);
    shares.stream.add(_media(b));
    await dialog(t);
    await confirm(t, 1);
    await t.pumpAndSettle();
    expect(client.files.single.path, b.path);
    expect(refreshed, 1);
    expect(find.byType(AlertDialog), findsNothing);
    expect(a.existsSync() && b.existsSync(), isTrue);
  });

  testWidgets(
      'Android share cancellation releases the plugin copy but keeps originals',
      (t) async {
    final original = source('external/source.epub');
    final cached = source('cache/source.epub');
    final nested = source('cache/subdir/other.epub');
    await mount(t, android: true);
    shares.initial.complete(SharedMedia(attachments: [
      for (final file in [original, cached, nested])
        SharedAttachment(path: file.path, type: SharedAttachmentType.file),
    ]));
    await dialog(t);
    await t.tap(find.text(l.commonCancel));
    await _wait(t, () => !cached.existsSync());
    expect(original.readAsStringSync(), 'synthetic');
    expect(nested.readAsStringSync(), 'synthetic');
    expect(client.files, isEmpty);
  });

  testWidgets('Android cancel clears only the selected private picker copy',
      (t) async {
    final external = source('private.epub');
    final copy = source('cache/file_picker/100/private.epub');
    final sibling = source('cache/file_picker/100/another.epub');
    await mount(t, android: true);
    await t.tap(find.text('Pick'));
    await t.tap(find.text('Pick'));
    expect(picking, [true]);
    expect(picker.calls, 1);
    picker.choose(copy);
    await dialog(t);
    expect(picking, [true, false]);
    await t.tap(find.text(l.commonCancel));
    await _wait(t, () => !copy.existsSync());
    await t.pumpAndSettle();
    expect(client.files, isEmpty);
    expect(external.readAsStringSync(), 'synthetic');
    expect(sibling.readAsStringSync(), 'synthetic');
  });

  testWidgets(
      'stale picker result is released without opening a new confirmation',
      (t) async {
    final copy = source('cache/file_picker/200/picked.epub');
    await mount(t, android: true);
    await t.tap(find.text('Pick'));
    connection.disconnect();
    expect(await connection.connect(), isTrue);
    picker.choose(copy);
    await _wait(t, () => !copy.parent.existsSync());
    expect(picking, [true, false]);
    expect(find.byType(AlertDialog), findsNothing);
    expect(client.files, isEmpty);
  });

  testWidgets(
      'Back during upload cancels, refreshes once and releases the alias only',
      (t) async {
    final original = source('provider.bin');
    final sent = Completer<Map<String, dynamic>>();
    client.send = (_) => sent.future;
    await mount(t, android: true);
    await t.tap(find.text('Pick'));
    picker.choose(original, name: 'display.epub');
    await dialog(t);
    await confirm(t, 1);
    await _wait(t, () => client.files.isNotEmpty);
    final staged = client.files.single;
    expect(p.basename(staged.path), 'display.epub');
    expect(staged.readAsStringSync(), 'synthetic');
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(client.tokens.single.isCancelled, isTrue);
    expect(refreshed, 1);
    expect(find.text(l.onlineImportUnconfirmed), findsOneWidget);
    sent.complete({'bookKey': 'late'});
    await _wait(t, () => !staged.parent.existsSync());
    expect(original.readAsStringSync(), 'synthetic');
    expect(refreshed, 1);
    expect(errors, isEmpty);
  });

  testWidgets(
      'an ambiguous failure halts the remaining uploads and asks for a refresh',
      (t) async {
    final error = DioException(requestOptions: RequestOptions(path: '/import'));
    client.send = (_) async => throw error;
    await mount(t);
    drop(t, [source('a.epub'), source('b.epub')]);
    await dialog(t);
    await confirm(t, 2);
    await t.pumpAndSettle();
    expect(errors, [error]);
    expect(refreshed, 1);
    expect(client.files, hasLength(1));
    expect(find.text(l.onlineImportUnconfirmed), findsOneWidget);
    expect(find.text(l.commonCanceled), findsOneWidget);
    await t.tap(find.text(l.commonOk));
    await t.pumpAndSettle();
    expect(refreshed, 1);
    expect(client.files, hasLength(1));
  });
}
