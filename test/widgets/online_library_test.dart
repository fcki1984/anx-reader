import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart'
    show LibraryRestartGate, libraryProcessMatches;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:anx_reader/page/online/online_comic.dart';
import 'package:anx_reader/page/online/online_file_intake.dart';
import 'package:anx_reader/page/online/online_library.dart';
import 'package:anx_reader/page/online/online_shelf.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _me = '/api/auth/me';
const _books = '/api/books';
const _comic = '/api/books/comic';
const _groups = '/api/groups';
const _appearance = '/api/preferences/values/appearance';
const _shelf = '/api/preferences/values/shelf';
const _logout = '/api/auth/logout';

class _Hold {
  bool received = false, returned = false;
  final _gate = Completer<void>();
  void release() {
    if (!_gate.isCompleted) _gate.complete();
  }
}

class _Cloud {
  late final HttpServer server;
  final network = StreamController<bool>.broadcast(sync: true);
  final requests = <String>[];
  final errors = <String>[];
  final status = <String, int>{};
  final _held = <String, _Hold>{};
  final _allHolds = <_Hold>[];
  String title = 'Evening tide', device = 'phone';
  int seq = 24;
  Object logoutReply = {'ok': true};
  bool showStatistics = false, showAi = true, showNotes = false;
  bool dark = true, homeComics = false, autoHide = false;
  Map<String, Object?>? bookReply;
  late final Map<String, String> config;
  late final Directory root;

  _Hold hold(String path) {
    final hold = _Hold();
    _allHolds.add(hold);
    return _held[path] = hold;
  }

  int count(String path) => requests.where((s) => s == 'GET $path').length;
  List<String> get writes =>
      requests.where((s) => !s.startsWith('GET ')).toList();

  Future<void> start() async {
    root = await Directory.systemTemp.createTemp('online-library-ui-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = testTempDirOverride = root;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    config = {
      'url': 'http://127.0.0.1:${server.port}',
      'libraryId': 'shelf',
      'generation': 'first',
      'deviceId': 'phone',
      'token': 'synthetic',
    };
    server.listen(_serve);
    SharedPreferences.setMockInitialValues({
      'draft': 'local',
      'bottomNavigatorShowStatistics': true,
      'bottomNavigatorShowAI': false,
      'bottomNavigatorShowNote': true,
      'themeMode': 'light',
    });
    LibraryWorkspace.simulateRestart();
    await LibraryWorkspace.startApplication();
    await Prefs().initPrefs();
    await LibraryWorkspace.scheduleCloud(config, deviceName: 'Pocket Reader');
    LibraryWorkspace.simulateRestart();
    await LibraryWorkspace.startApplication();
    await Prefs().initPrefs();
    expect(LibraryWorkspace.onlineLibrary, isTrue);
    expect(Prefs().cloudSyncConfig, config);
  }

  Future<void> _serve(HttpRequest request) async {
    final path = request.uri.path;
    requests.add('${request.method} $path');
    if (request.headers.value('authorization') != 'Bearer synthetic' ||
        request.headers.value('x-anx-library') != 'shelf' ||
        request.headers.value('x-anx-generation') != 'first' ||
        request.headers.value('cookie') != null) {
      errors.add('Incorrect device headers on $path');
    }
    final hold = _held.remove(path);
    final code = status[path] ?? 200;
    // Capture the response before the hold so a slow request cannot see a
    // later visit's title or navigation preferences.
    final payload = switch (path) {
      _me => {
          'libraryId': 'shelf',
          'generation': 'first',
          'deviceId': device,
          'latestSeq': seq
        },
      _comic => {
          'bookKey': 'comic',
          'title': 'Panels',
          'format': 'cbz',
          'fileSha256': 'panels',
          'serverSeq': seq,
        },
      _books => bookReply ??
          {
            'books': [
              {
                'bookKey': 'same-book',
                'title': title,
                'author': 'Writer',
                'format': 'epub',
                'fileSha256': 'edition',
                'readingPercentage': seq / 100,
                'lastReadPosition': 'page-$seq',
                'serverSeq': seq,
              },
              {
                'bookKey': 'comic',
                'title': 'Panels',
                'format': 'cbz',
                'fileSha256': 'panels',
              },
            ],
          },
      _groups => {'groups': []},
      _shelf => {
          'values': {
            'bookshelfListView': true,
            'autoHideBottomBar': autoHide,
            'webShelfHome': homeComics ? 'comic' : 'book',
            'bottomNavigatorShowStatistics': showStatistics,
            'bottomNavigatorShowAI': showAi,
            'bottomNavigatorShowNote': showNotes,
          }
        },
      _appearance => {
          'values': {
            'themeMode': dark ? 'dark' : 'light',
            'themeColor': 'pine',
            'eInkMode': false,
            'trueDarkMode': dark,
            'reduceMotion': true,
          }
        },
      _logout => logoutReply,
      _ => null,
    };
    if (payload == null) errors.add('Unexpected request $path');
    if (hold != null) {
      hold.received = true;
      await hold._gate.future;
    }
    try {
      await request.drain<void>();
      request.response
        ..statusCode = payload == null ? 404 : code
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(code == 200 ? payload : {'error': 'unavailable'}));
      await request.response.close();
    } on IOException {
      // Changing libraries or closing a pending view can close the socket.
    } finally {
      hold?.returned = true;
    }
  }

  Future<void> close() async {
    for (final held in _allHolds) {
      held.release();
    }
    await network.close();
    await server.close(force: true);
    testDocumentsPathOverride = null;
    testCacheDirOverride = testTempDirOverride = null;
    SyncClientFactory.resetCurrentClient();
    LibraryWorkspace.simulateRestart();
    SharedPreferences.setMockInitialValues({});
    await root.delete(recursive: true);
    expect(errors, isEmpty);
  }
}

class _Screen {
  _Screen(this.t, this.cloud);
  final WidgetTester t;
  final _Cloud cloud;
  late final L10n l;

  Future<void> mount({List<String> args = const []}) async {
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        locale: const Locale('zh', 'CN'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        builder: (_, child) => LibraryRestartGate(child: child!),
        home: OnlineLibrary(
            key: onlineLibraryKey,
            network: cloud.network.stream,
            launchArguments: args),
      ),
    ));
    await until(() => find.byType(OnlineLibrary).evaluate().isNotEmpty);
    l = L10n.of(t.element(find.byType(OnlineLibrary)));
  }

  // Real sockets progress in runAsync. Keep Flutter's fake clock below the
  // next heartbeat while waiting for the particular UI outcome under test.
  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 160; i++) {
      await t.pump(const Duration(milliseconds: 12));
      expect(t.takeException(), isNull);
      if (done()) return;
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 6)));
    }
    fail(
        'Online UI did not settle. Requests ${cloud.requests}, errors ${cloud.errors}, '
        'text ${t.widgetList<Text>(find.byType(Text)).map((w) => w.data)}');
  }

  Future<void> visible(String text) =>
      until(() => find.text(text).evaluate().isNotEmpty);
  Future<void> tap(Finder finder) async {
    await t.ensureVisible(finder);
    await t.tap(finder);
    await t.pump();
  }

  Future<void> onShelf() async {
    await visible(cloud.title);
    await until(() =>
        find.byIcon(Icons.bar_chart_outlined).evaluate().isNotEmpty ==
            cloud.showStatistics &&
        find.byIcon(Icons.auto_awesome_outlined).evaluate().isNotEmpty ==
            cloud.showAi &&
        find.byIcon(Icons.sticky_note_2_outlined).evaluate().isNotEmpty ==
            cloud.showNotes);
    await t.pumpAndSettle();
    expect(find.byType(OnlineShelf), findsOneWidget);
    expect(t.widget<OnlineFileIntake>(find.byType(OnlineFileIntake)).online,
        isTrue);
    expect(find.byTooltip(l.bookshelfAddBooks), findsOneWidget);
    expect(find.textContaining('${cloud.seq}%'), findsOneWidget);
  }

  void noShelf() {
    expect(find.byType(OnlineShelf, skipOffstage: false), findsNothing);
    expect(find.byTooltip(l.bookshelfAddBooks), findsNothing);
    expect(find.byTooltip(l.commonRefresh), findsNothing);
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.byType(NavigationRail), findsNothing);
    if (find.byType(OnlineFileIntake).evaluate().isNotEmpty) {
      expect(t.widget<OnlineFileIntake>(find.byType(OnlineFileIntake)).online,
          isFalse);
    }
    expect(LibraryWorkspace.onlineLibrary, isTrue);
    expect(SyncClientFactory.currentClient, isNull);
  }

  Future<void> refresh() => tap(find.byTooltip(l.commonRefresh));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Cloud cloud;
  setUp(() async {
    final original = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = original);
    cloud = _Cloud();
    await cloud.start();
    addTearDown(cloud.close);
  });

  void check(String name, Future<void> Function(_Screen screen) run,
      {Size size = const Size(390, 790)}) {
    testWidgets(name, (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = size;
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      try {
        await run(_Screen(t, cloud));
        expect(t.takeException(), isNull);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        // A cancelled Dio request dispatches error interceptors via timers.
        await t.pump(Duration.zero);
      }
    });
  }

  check(
      'online phone waits for identity and books, then refreshes titles and visible tabs',
      (s) async {
    final me = cloud.hold(_me), books = cloud.hold(_books);
    await s.mount();
    await s.until(() => me.received);
    expect(find.text(s.l.onlineChecking), findsOneWidget);
    s.noShelf();
    expect(cloud.requests, ['GET $_me']);
    me.release();
    await s.until(() => books.received);
    s.noShelf();
    expect(cloud.requests, ['GET $_me', 'GET $_books']);
    books.release();
    await s.onShelf();
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.byType(NavigationRail), findsNothing);
    expect(Theme.of(s.t.element(find.byType(OnlineShelf))).brightness,
        Brightness.dark);
    expect(find.text(s.l.navBarAI), findsOneWidget);
    expect(find.text(s.l.navBarStatistics), findsNothing);
    expect(find.text(s.l.navBarNotes), findsNothing);
    cloud
      ..title = 'Morning tide'
      ..seq = 25
      ..showAi = false
      ..showNotes = true
      ..showStatistics = true
      ..dark = false;
    await s.refresh();
    await s.onShelf();
    expect(find.text('Evening tide'), findsNothing);
    expect(find.text(s.l.navBarAI), findsNothing);
    expect(find.text(s.l.navBarStatistics), findsOneWidget);
    expect(find.text(s.l.navBarNotes), findsOneWidget);
    expect(Theme.of(s.t.element(find.byType(OnlineShelf))).brightness,
        Brightness.light);
    expect(cloud.count(_books), 2);
    expect(cloud.writes, isEmpty);
    expect(Prefs().prefs.getKeys(), {'anxCloudInfo'});
    await expectLater(DBHelper().database, throwsStateError);
  });

  check(
      'disconnect removes the whole shelf and a delayed refresh cannot restore it',
      (s) async {
    await s.mount();
    await s.onShelf();
    final pending = cloud.hold(_books);
    final oldStyle = cloud.hold(_appearance);
    cloud
      ..title = 'Missed reply'
      ..showAi = true
      ..dark = true;
    await s.refresh();
    await s.until(() => pending.received && oldStyle.received);
    cloud.network.add(false);
    await s.t.pump();
    expect(find.text(s.l.cloudPaused), findsOneWidget);
    expect(find.text(s.l.onlineReconnect), findsOneWidget);
    expect(find.text('Evening tide', skipOffstage: false), findsNothing);
    expect(Prefs().cloudSyncConfig, cloud.config);
    s.noShelf();

    cloud
      ..title = 'After reconnect'
      ..seq = 27
      ..showAi = false
      ..showNotes = true
      ..dark = false;
    final books = cloud.hold(_books);
    cloud.network.add(true);
    await s.until(() => books.received);
    expect(find.text(s.l.onlineChecking), findsOneWidget);
    expect(cloud.count(_me), 2);
    s.noShelf();
    books.release();
    await s.onShelf();
    pending.release();
    oldStyle.release();
    await s.until(() => pending.returned && oldStyle.returned);
    // Ensure the old callbacks have run. The next live check must preserve
    // the new visit rather than restoring the delayed presentation.
    await s.t.pump(const Duration(seconds: 15));
    await s.until(() => cloud.count(_me) == 3);
    await s.onShelf();
    expect(find.text('Missed reply'), findsNothing);
    expect(find.text(s.l.navBarAI), findsNothing);
    expect(find.text(s.l.navBarNotes), findsOneWidget);
    expect(Theme.of(s.t.element(find.byType(OnlineShelf))).brightness,
        Brightness.light);
    expect(cloud.count(_books), 3);
    expect(cloud.writes, isEmpty);
  });

  check(
      'a failed shelf refresh locks editing and reconnect waits for server books',
      (s) async {
    await s.mount();
    await s.onShelf();
    cloud.status[_books] = 503;
    await s.refresh();
    await s.visible(s.l.cloudPaused);
    s.noShelf();
    final requests = List.of(cloud.requests);
    await s.t.pump(const Duration(seconds: 45));
    expect(cloud.requests, requests);
    expect(find.text(s.l.cloudChange), findsOneWidget);
    expect(find.text(s.l.onlineReturn), findsOneWidget);
    cloud.status.clear();
    cloud
      ..title = 'Revised online'
      ..seq = 26;
    final wait = cloud.hold(_books);
    await s.tap(find.text(s.l.onlineReconnect));
    await s.until(() => wait.received);
    expect(cloud.requests.skip(requests.length), ['GET $_me', 'GET $_books']);
    expect(find.text(s.l.onlineChecking), findsOneWidget);
    s.noShelf();
    wait.release();
    await s.onShelf();
    expect(find.text('Evening tide'), findsNothing);
    expect(cloud.writes, isEmpty);
  });

  check(
      'cold offline launch never reoffers an old file argument after reconnect',
      (s) async {
    final path = '${cloud.root.path}/offline.epub';
    await s.t.runAsync(() => File(path).writeAsString('synthetic file'));
    cloud.status[_me] = 503;
    await s.mount(args: [path]);
    await s.visible(s.l.onlineImportUnavailable);
    expect(find.text(s.l.cloudPaused), findsOneWidget);
    expect(cloud.requests, ['GET $_me']);
    s.noShelf();
    cloud.status.clear();
    await s.tap(find.text(s.l.onlineReconnect));
    await s.onShelf();
    expect(find.text(s.l.onlineImportUnavailable), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('offline.epub'), findsNothing);
    expect(
        await s.t.runAsync(() => File(path).readAsString()), 'synthetic file');
    expect(cloud.writes, isEmpty);
  });

  check(
      'wide shell honors cloud tabs and default shelf again after backgrounding',
      (s) async {
    cloud
      ..showAi = false
      ..showStatistics = true
      ..showNotes = true;
    await s.mount();
    await s.onShelf();
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.text(s.l.navBarStatistics), findsOneWidget);
    expect(find.text(s.l.navBarAI), findsNothing);
    final app = onlineLibraryKey.currentState!;
    app.didChangeAppLifecycleState(AppLifecycleState.hidden);
    app.didChangeAppLifecycleState(AppLifecycleState.paused);
    await s.visible(s.l.cloudPaused);
    s.noShelf();
    final reads = cloud.requests.length;
    cloud.network.add(false);
    cloud.network.add(true);
    await s.t.pump(const Duration(seconds: 40));
    expect(cloud.requests, hasLength(reads));
    cloud
      ..homeComics = true
      ..showAi = true
      ..showStatistics = false
      ..showNotes = false;
    app.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await s.visible('Panels');
    await s.visible(s.l.navBarAI);
    expect(find.text(s.l.navBarNotes), findsNothing);
    expect(find.text(s.l.navBarStatistics), findsNothing);
    expect(find.text('Evening tide'), findsNothing);
    expect(cloud.requests.skip(reads).take(2), ['GET $_me', 'GET $_books']);
    expect(cloud.writes, isEmpty);
  }, size: const Size(1140, 750));

  check('revoked identity removes old views and requires a new sign-in',
      (s) async {
    await s.mount();
    await s.onShelf();
    cloud.status[_me] = 401;
    await s.t.pump(const Duration(seconds: 15));
    await s.visible(s.l.cloudAccessLost);
    s.noShelf();
    expect(find.text(s.l.onlineReconnect), findsNothing);
    expect(find.text(s.l.cloudChange), findsOneWidget);
    final count = cloud.requests.length;
    cloud.status.clear();
    cloud.network.add(false);
    cloud.network.add(true);
    await s.t.pump(const Duration(seconds: 31));
    expect(cloud.requests, hasLength(count));
    await s.tap(find.text(s.l.cloudChange));
    await s.visible(s.l.settingsSyncWebdavPassword);
    expect(find.text(cloud.config['url']!), findsOneWidget);
    expect(find.text('Pocket Reader'), findsOneWidget);
    expect(find.text(cloud.config['token']!), findsNothing);
    await s.tap(find.text(s.l.commonCancel));
    await s.t.pumpAndSettle();
    expect(find.text(s.l.cloudAccessLost), findsOneWidget);
    expect(cloud.writes, isEmpty);
  });

  check(
      'identity mismatch at startup never loads books, settings or local data',
      (s) async {
    cloud.device = 'replaced';
    await s.mount();
    await s.visible(s.l.cloudAccessLost);
    expect(cloud.requests, ['GET $_me']);
    s.noShelf();
    expect(find.text(s.l.onlineReconnect), findsNothing);
    expect(Prefs().prefs.containsKey('draft'), isFalse);
  });

  check('an unreadable profile asks for sign-in without contacting the server',
      (s) async {
    await Prefs().prefs.setString('anxCloudInfo', '{');
    await s.mount();
    await s.visible(s.l.cloudAccessLost);
    expect(find.text(s.l.cloudChange), findsOneWidget);
    expect(find.text(s.l.onlineReturn), findsOneWidget);
    expect(find.text(s.l.cloudSignOut), findsNothing);
    s.noShelf();
    expect(cloud.requests, isEmpty);
  });

  check(
      'cancel keeps the shelf, explicit return waits for restart and preserves the login',
      (s) async {
    await s.mount();
    await s.onShelf();
    Future<void> ask() async {
      await s.tap(find.byTooltip(s.l.onlineLibraryMenu));
      await s.t.pumpAndSettle();
      await s.tap(find.text(s.l.onlineReturn));
      await s.t.pumpAndSettle();
      expect(find.text(s.l.onlineReturnHint), findsOneWidget);
    }

    await ask();
    await s.tap(find.text(s.l.commonCancel));
    await s.t.pumpAndSettle();
    await s.onShelf();
    expect(LibraryWorkspace.switching, isFalse);
    await ask();
    await s.tap(find.widgetWithText(FilledButton, s.l.onlineReturn));
    await s.visible(s.l.cloudReopen);
    expect(LibraryWorkspace.switching, isTrue);
    expect(LibraryWorkspace.onlineLibrary, isTrue);
    expect(Prefs().cloudSyncConfig, cloud.config);
    expect(cloud.writes, isEmpty);
    expect(cloud.network.hasListener, isFalse);
    s.noShelf();
    await s.t.pumpWidget(const SizedBox.shrink());
    LibraryWorkspace.simulateRestart();
    await LibraryWorkspace.startApplication();
    await Prefs().initPrefs();
    expect(LibraryWorkspace.onlineLibrary, isFalse);
    expect(Prefs().prefs.getString('draft'), 'local');
    expect(Prefs().cloudSyncConfig, isEmpty);
    expect(Prefs().prefs.getBool('bottomNavigatorShowAI'), isFalse);
  });

  check('auto-hide keeps a stable viewport and leaves no blank strip',
      (s) async {
    cloud.autoHide = true;
    cloud.bookReply = {
      'books': [
        for (int i = 0; i < 80; i++)
          {
            'bookKey': 'id-$i',
            'title': i == 79 ? cloud.title : 'Volume $i',
            'author': 'Writer',
            'format': 'epub',
            'fileSha256': 'edition$i',
            'readingPercentage': i == 79 ? cloud.seq / 100 : 0,
            'lastReadPosition': 'page-24',
            'serverSeq': cloud.seq,
          },
      ]
    };
    await s.mount();
    await s.onShelf();
    final list = find.descendant(
        of: find.byType(OnlineShelf), matching: find.byType(CustomScrollView));
    final nav = find.byType(NavigationBar);
    final top = s.t.getTopLeft(nav).dy;
    final size = s.t.getSize(list);
    expect(s.t.getBottomLeft(list).dy, 790);
    await s.t.drag(list, const Offset(0, -300));
    await s.t.pumpAndSettle();
    expect(s.t.getTopLeft(nav).dy, greaterThanOrEqualTo(790));
    expect(s.t.getSize(list), size);
    await s.t.drag(list, const Offset(0, 170));
    await s.t.pumpAndSettle();
    expect(s.t.getTopLeft(nav).dy, top);
    expect(s.t.getSize(list), size);
  });

  check('online shelf re-reads only on a changed server sequence', (s) async {
    await s.mount();
    await s.onShelf();
    expect(cloud.count(_books), 1);
    await s.t.pump(const Duration(seconds: 16));
    await s.until(() => cloud.count(_me) == 2);
    await s.t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await s.t.pump();
    expect(cloud.count(_books), 1);
    cloud
      ..title = 'Morning tide'
      ..seq = 25
      ..showAi = false;
    await s.t.pump(const Duration(seconds: 16));
    await s.onShelf();
    expect(find.text('Evening tide'), findsNothing);
    expect(find.text(s.l.navBarAI), findsNothing);
    expect(cloud.count(_books), 2);
    expect(cloud.writes, isEmpty);
  });

  check('an Android engine may not reuse a stale process library on a switch',
      (s) async {
    const channel = MethodChannel('com.anxcye.anx_reader/library');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var active = LibraryWorkspace.scope;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'launchLibraryScope');
      return active;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    expect(await libraryProcessMatches(), isTrue);
    active = null;
    expect(await libraryProcessMatches(), isFalse);
    active = LibraryWorkspace.scope;
    await LibraryWorkspace.scheduleLocal();
    LibraryWorkspace.simulateRestart();
    await LibraryWorkspace.startApplication();
    expect(await libraryProcessMatches(), isFalse);
    active = null;
    expect(await libraryProcessMatches(), isTrue);
  });

  for (final (code, confirmed, reply) in [
    (200, true, <String, bool>{'ok': true}),
    (200, false, <String, bool>{'ok': false}),
    (200, false, <String, bool>{}),
    (403, false, <String, bool>{}),
    (503, false, <String, bool>{}),
  ]) {
    check(
        'sign-out HTTP $code $reply clears the login and reports any unconfirmed revocation',
        (s) async {
      await s.mount();
      await s.onShelf();
      cloud.status[_logout] = code;
      cloud.logoutReply = reply;
      cloud.network.add(false);
      await s.visible(s.l.cloudPaused);
      await s.tap(find.text(s.l.cloudSignOut));
      await s.t.pumpAndSettle();
      expect(find.text(s.l.cloudSignOutHint), findsOneWidget);
      await s.tap(find.widgetWithText(FilledButton, s.l.cloudSignOut));
      await s.visible(s.l.cloudReopen);
      expect(find.text(s.l.cloudRevokePending),
          !confirmed ? findsOneWidget : findsNothing);
      expect(LibraryWorkspace.revokePending, !confirmed);
      expect(cloud.writes, ['POST $_logout']);
      expect(Prefs().cloudSyncConfig, isEmpty);
      expect(LibraryWorkspace.switching, isTrue);
      s.noShelf();
    });
  }

  check('a 200 response missing the book list cannot unlock the online shelf',
      (s) async {
    cloud.bookReply = {};
    await s.mount();
    await s.visible(s.l.cloudPaused);
    s.noShelf();
    expect(cloud.requests, ['GET $_me', 'GET $_books']);
    for (final broken in <Object?>[
      null,
      [null],
      [{}],
      [
        {'bookKey': ' '}
      ],
      [
        {'bookKey': 7}
      ],
      [
        {'bookKey': 'duplicate'},
        {'bookKey': 'duplicate'}
      ],
      'no list'
    ]) {
      cloud.bookReply = {'books': broken};
      await s.tap(find.text(s.l.onlineReconnect));
      await s.visible(s.l.cloudPaused);
      s.noShelf();
    }
    cloud.bookReply = {'books': []};
    await s.tap(find.text(s.l.onlineReconnect));
    await s.visible(s.l.bookshelfTips_1);
    expect(find.byType(OnlineShelf), findsOneWidget);
    expect(cloud.writes, isEmpty);
  });

  check('an open reader is removed offline and a deleted book is checked anew',
      (s) async {
    await s.mount();
    await s.onShelf();
    await s.tap(find.byKey(const ValueKey('online-shelf-comic')));
    await s.visible('Panels');
    final old = cloud.hold(_comic);
    await s.tap(find.byKey(const ValueKey('online-book-comic')));
    await s.until(() => old.received);
    expect(find.byType(OnlineComic), findsOneWidget);
    cloud.network.add(false);
    await s.visible(s.l.cloudPaused);
    s.noShelf();
    expect(find.byType(OnlineComic, skipOffstage: false), findsNothing);

    cloud.status[_comic] = 404;
    cloud.title = 'Current catalog';
    cloud.bookReply = {
      'books': [
        {
          'bookKey': 'same-book',
          'title': cloud.title,
          'format': 'epub',
          'fileSha256': 'edition',
          'readingPercentage': .24,
        }
      ]
    };
    cloud.network.add(true);
    await s.visible(s.l.onlineReadingChanged);
    expect(cloud.count(_comic), 2);
    old.release();
    await s.until(() => old.returned);
    final next = cloud.hold(_books);
    await s.tap(find.byType(BackButton));
    await s.until(() => next.received);
    next.release();
    await s.until(() => next.returned && cloud.count(_groups) >= 3);
    await s.onShelf();
    expect(find.byType(OnlineComic, skipOffstage: false), findsNothing);
    expect(find.text('Panels', skipOffstage: false), findsNothing);
    expect(cloud.writes, isEmpty);
  });

  check(
      'rapid reconnect discards the old popup and search before showing the latest books',
      (s) async {
    await s.mount();
    await s.onShelf();
    await s.t.enterText(find.byType(TextField), 'no such book');
    await s.visible(s.l.bookshelfNoMatches);
    await s.tap(find.byTooltip(s.l.onlineLibraryMenu));
    await s.t.pumpAndSettle();
    expect(find.text(s.l.cloudSignOut), findsOneWidget);
    final books = cloud.hold(_books);
    cloud.title = 'New shelf';
    cloud.network.add(false);
    cloud.network.add(true);
    await s.until(() => books.received);
    s.noShelf();
    expect(find.text(s.l.cloudSignOut, skipOffstage: false), findsNothing);
    expect(find.text(s.l.bookshelfTips_1), findsNothing);
    expect(find.text(s.l.bookshelfNoMatches), findsNothing);
    expect(find.text(s.l.onlineChecking), findsOneWidget);
    books.release();
    await s.onShelf();
    expect(find.text('no such book'), findsNothing);
    expect(find.text(s.l.cloudSignOut), findsNothing);
    expect(cloud.writes, isEmpty);
  });

  check(
      'a pending file confirmation cannot cover the new visit or submit the old file',
      (s) async {
    final original = File('${cloud.root.path}/unconfirmed.epub');
    await s.t.runAsync(() => original.writeAsString('synthetic file'));
    await s.mount(args: [original.path]);
    await s.visible(s.l.onlineImportTarget);
    await s.visible(cloud.title);
    await s.t.pump(const Duration(milliseconds: 250));
    expect(find.text('unconfirmed.epub'), findsOneWidget);
    cloud.title = 'Other device updated this';
    final books = cloud.hold(_books);
    cloud.network.add(false);
    cloud.network.add(true);
    await s.until(() => books.received);
    s.noShelf();
    expect(find.byType(AlertDialog, skipOffstage: false), findsNothing);
    books.release();
    await s.onShelf();
    expect(find.text('unconfirmed.epub'), findsNothing);
    expect(find.byType(AlertDialog, skipOffstage: false), findsNothing);
    expect(cloud.writes, isEmpty);
    expect(await s.t.runAsync(original.readAsString), 'synthetic file');
  });

  check(
      'failed refresh of device authorization in cloud settings removes the shelf',
      (s) async {
    await s.mount();
    await s.onShelf();
    cloud.status[_appearance] = 403;
    await s.refresh();
    await s.visible(s.l.cloudAccessLost);
    s.noShelf();
    expect(find.text(s.l.onlineReconnect), findsNothing);
    expect(cloud.writes, isEmpty);
  });
}
