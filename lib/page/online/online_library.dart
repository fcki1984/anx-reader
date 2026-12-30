import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/sync.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/tts/online_library_audio.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'online_appearance.dart';
import 'online_comic.dart';
import 'online_file_intake.dart';
import 'online_shelf.dart';
import 'online_surface.dart';

final onlineLibraryKey = GlobalKey<OnlineLibraryState>();

enum _Choice { account, local, logout }

/// The session owns all online routes. Neither the local HomePage nor a local
/// database is created here, including when a cold launch cannot sign in.
class OnlineLibrary extends ConsumerStatefulWidget {
  const OnlineLibrary(
      {super.key, this.launchArguments = const [], this.network});
  final List<String> launchArguments;
  final Stream<bool>? network;

  @override
  ConsumerState<OnlineLibrary> createState() => OnlineLibraryState();
}

class OnlineLibraryState extends ConsumerState<OnlineLibrary>
    with WidgetsBindingObserver {
  OnlineConnection? _session;
  StreamSubscription<OnlineConnectionState>? _states;
  final _intake = GlobalKey<OnlineFileIntakeState>();
  GlobalKey<OnlineComicState> _comic = GlobalKey();
  GlobalKey<OnlineSurfaceState> _surface = GlobalKey();
  GlobalKey<NavigatorState> _navigator = GlobalKey();
  OnlineAppearance _appearance = const OnlineAppearance();
  String? _path, _bookKey, _version;
  bool _comicOpen = false, _scrollingDown = false, _exiting = false;
  Future<void>? _suspending;
  int _read = 0, _style = 0;
  bool _checkingProfile = true, _profileError = false, _started = false;
  bool _changing = false, _stopped = false, _hidden = false;
  List<CloudBookListEntry> _books = const [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (AnxPlatform.isAndroid) {
      OnlineLibraryAudio.instance.background.addListener(_playback);
    }
    LibraryWorkspace.restartRequired.addListener(_switching);
    unawaited(_open());
  }

  void _switching() {
    if (LibraryWorkspace.switching) stop();
  }

  Future<void> _open() async {
    final config = Prefs().cloudSyncConfig;
    if (!LibraryWorkspace.owns(config) ||
        ['token', 'deviceId', 'url', 'libraryId', 'generation'].any((k) =>
            config[k] is! String || (config[k] as String).trim().isEmpty)) {
      _checkingProfile = false;
      return;
    }
    if (AnxPlatform.isAndroid) {
      try {
        _profileError =
            await const MethodChannel('com.anxcye.anx_reader/library')
                    .invokeMethod<String>('isolatedWebViewScope') !=
                LibraryWorkspace.scope;
      } on PlatformException {
        _profileError = true;
      } on MissingPluginException {
        _profileError = true;
      }
    }
    if (!mounted || _stopped) return;
    _checkingProfile = false;
    if (_profileError) {
      setState(() {});
      return;
    }
    final client = CloudSyncClient(
      baseUrl: config['url'],
      deviceId: config['deviceId'],
      token: config['token'],
      libraryId: config['libraryId'],
      generation: config['generation'],
      isCurrent: () => mounted && !_stopped && LibraryWorkspace.owns(config),
    );
    final session = _session = OnlineConnection(
      client,
      onChanged: (_) {
        if (_path == null && !_changing && mounted && !_stopped) {
          unawaited(_reload());
        }
      },
      connectivity: widget.network ??
          Connectivity()
              .onConnectivityChanged
              .map((events) => events.any((e) => e != ConnectivityResult.none))
              .distinct(),
      refresh: (seq, current) async {
        final books = await client.listBooks();
        if (current()) _books = books;
      },
    );
    _states = session.changes.listen((state) {
      if (!mounted || _stopped) return;
      if (state != OnlineConnectionState.online) {
        _scrollingDown = false;
        _books = const [];
        _appearance = const OnlineAppearance();
        _navigator = GlobalKey();
        final stale = _surface.currentState;
        _surface = GlobalKey();
        _comic = GlobalKey();
        if (stale != null) unawaited(stale.release());
      } else {
        unawaited(_styleFromCloud(session));
      }
      // A failed first check consumes launch arguments and pending shares
      // under a closed gate. A later connect must never re-offer them.
      if (state != OnlineConnectionState.checking) _started = true;
      setState(() {});
    });
    if (!_hidden) await session.connect();
  }

  Future<void> _styleFromCloud(OnlineConnection session) async {
    final id = ++_style;
    final epoch = session.epoch;
    try {
      final result = await OnlineAppearance.load(session.client);
      if (mounted && session.isCurrent(epoch) && id == _style) {
        setState(() => _appearance = result);
      }
    } on CloudAuthRevokedException catch (error) {
      session.fail(error, epoch: epoch);
    } catch (_) {
      // A missing theme font cannot prevent opening an otherwise valid book.
      if (session.isCurrent(epoch)) await session.check();
    }
  }

  bool get _listening =>
      AnxPlatform.isAndroid && OnlineLibraryAudio.instance.backgroundActive;

  void _playback() {
    if (!_hidden ||
        _listening ||
        _stopped ||
        _exiting ||
        _session?.online != true) {
      return;
    }
    _suspending ??= _suspend().whenComplete(() => _suspending = null);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_stopped || _changing || _exiting) return;
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      if (_hidden) return;
      _hidden = true;
      if (!_listening &&
          _intake.currentState?.picking != true &&
          _surface.currentState?.picking != true) {
        _suspending ??= _suspend().whenComplete(() => _suspending = null);
      }
    } else if (state == AppLifecycleState.resumed) {
      _surface.currentState?.returnedFromPicker();
      if (!_hidden) return;
      _hidden = false;
      if (_suspending == null) unawaited(_resume());
    }
  }

  Future<void> _resume() async {
    final session = _session;
    if (session == null || _hidden || _exiting || _stopped) return;
    if (session.online) {
      await session.check();
    } else {
      await session.connect();
    }
  }

  Future<bool> _flush() async {
    await _comic.currentState?.finish();
    return await _surface.currentState?.checkpoint() ?? true;
  }

  Future<void> _suspend() async {
    final session = _session;
    if (session == null) return;
    final epoch = session.epoch;
    try {
      await _flush().timeout(const Duration(seconds: 3));
    } catch (_) {
      // Only a confirmed position will be used when the app returns.
    }
    if (!mounted || _stopped || _exiting) return;
    if (epoch == session.epoch || _hidden) session.suspend();
    if (!_hidden) await _resume();
  }

  Future<bool> prepareClose() async {
    final session = _session;
    if (session == null || !session.online || _stopped) return true;
    _exiting = true;
    try {
      if (await _flush() || !session.online) {
        await _surface.currentState?.release();
        return true;
      }
    } catch (_) {
      if (!session.online) return true;
    }
    _exiting = false;
    return false;
  }

  void stop() {
    if (_stopped) return;
    _stopped = true;
    final session = _session;
    _session = null;
    _books = const [];
    unawaited(_states?.cancel());
    session?.dispose();
    session?.client.close();
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (AnxPlatform.isAndroid) {
      OnlineLibraryAudio.instance.background.removeListener(_playback);
    }
    LibraryWorkspace.restartRequired.removeListener(_switching);
    _stopped = true;
    unawaited(_states?.cancel());
    _session?.dispose();
    _session?.client.close();
    super.dispose();
  }

  Future<void> _change(_Choice choice) async {
    if (_stopped || _changing) return;
    final t = L10n.of(context);
    setState(() => _changing = true);
    try {
      if (choice == _Choice.account) {
        await showAnxCloudLoginDialog(context, ref);
        return;
      }
      final logout = choice == _Choice.logout;
      final accepted = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
                scrollable: true,
                title: Text(logout ? t.cloudSignOut : t.onlineReturn),
                content: Text(logout ? t.cloudSignOutHint : t.onlineReturnHint),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(c, false),
                      child: Text(t.commonCancel)),
                  FilledButton(
                      onPressed: () => Navigator.pop(c, true),
                      child: Text(logout ? t.cloudSignOut : t.onlineReturn)),
                ],
              ));
      if (accepted != true || !mounted || _stopped) return;
      final session = _session;
      session?.suspend();
      if (logout) {
        if (session != null) {
          try {
            await session.client.logout().timeout(const Duration(seconds: 5));
          } catch (_) {
            LibraryWorkspace.revokePending = true;
          }
        }
        await Prefs().clearCloudSyncSession();
      }
      await LibraryWorkspace.scheduleLocal();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(t.onlineSwitchFailed)));
      }
    } finally {
      if (mounted && !_stopped) setState(() => _changing = false);
    }
  }

  Future<void> _reload() async {
    final session = _session;
    if (session == null || !session.online) return;
    final id = ++_read;
    unawaited(_styleFromCloud(session));
    try {
      final result = await session.run(session.client.listBooks);
      if (mounted && session.online && id == _read) {
        setState(() => _books = result);
      }
    } catch (_) {
      // A failed visit is handled once at the library boundary.
    }
  }

  void _openPage(String path, {CloudBookListEntry? book}) {
    if (_path != null ||
        _changing ||
        _stopped ||
        _exiting ||
        _session?.online != true) {
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _path = path;
      _bookKey = book?.record.bookKey;
      _version = book?.blob.fileSha256;
      _comicOpen = book?.blob.format?.toLowerCase() == 'cbz';
    });
  }

  void _openBook(String key) {
    final book =
        _books.where((entry) => entry.record.bookKey == key).firstOrNull;
    if (book != null && book.blob.hasFile && !book.record.isDeleted) {
      _openPage('/read/${Uri.encodeComponent(key)}', book: book);
    }
  }

  void _backToShelf() {
    if (!mounted || _stopped || _path == null) return;
    setState(() {
      _path = _bookKey = _version = null;
      _comicOpen = _scrollingDown = false;
    });
    unawaited(_reload());
  }

  Widget _blocked(L10n t, OnlineConnection? session) {
    final checking =
        _checkingProfile || session?.state == OnlineConnectionState.checking;
    final revoked =
        session == null || session.state == OnlineConnectionState.revoked;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                if (checking)
                  const CircularProgressIndicator()
                else
                  Icon(revoked ? Icons.lock_outline : Icons.cloud_off_outlined,
                      size: 40, color: Theme.of(context).colorScheme.primary),
                const SizedBox(height: 18),
                Text(t.cloudCurrent,
                    style: Theme.of(context).textTheme.titleLarge),
                if (session != null)
                  Text(Uri.parse(session.client.baseUrl).authority),
                const SizedBox(height: 12),
                Text(
                    checking
                        ? t.onlineChecking
                        : _profileError
                            ? t.cloudWebViewUpdate
                            : revoked
                                ? t.cloudAccessLost
                                : t.cloudPaused,
                    textAlign: TextAlign.center),
                const SizedBox(height: 20),
                if (!checking && !revoked)
                  FilledButton(
                      onPressed: _changing ? null : session.connect,
                      child: Text(t.onlineReconnect)),
                if (!checking && !_profileError)
                  TextButton(
                      onPressed:
                          _changing ? null : () => _change(_Choice.account),
                      child: Text(t.cloudChange)),
                TextButton(
                    onPressed: _changing ? null : () => _change(_Choice.local),
                    child: Text(t.onlineReturn)),
                if (!checking && session != null)
                  TextButton(
                      onPressed:
                          _changing ? null : () => _change(_Choice.logout),
                      child: Text(t.cloudSignOut)),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_stopped) return const SizedBox.shrink();
    final t = L10n.of(context);
    final session = _session;
    if (session == null || !_started) return _blocked(t, session);
    final epoch = session.epoch;
    return OnlineFileIntake(
      key: _intake,
      client: session.client,
      online: session.online && !_changing,
      connection: session,
      onImported: _reload,
      onError: (error) => session.fail(error, epoch: epoch),
      launchArguments: widget.launchArguments,
      child: session.online
          ? _appearance.wrap(
              context, Builder(builder: (c) => _pages(c, session)))
          : _blocked(t, session),
    );
  }

  Widget _pages(BuildContext context, OnlineConnection session) {
    final path = _path;
    final visit = session.epoch;
    final animate = _appearance.openBookAnimation &&
        !MediaQuery.disableAnimationsOf(context);
    return NavigatorPopHandler<Object?>(
      onPopWithResult: (_) => _navigator.currentState?.maybePop(),
      child: Navigator(
        key: _navigator,
        pages: [
          MaterialPage<void>(
              key: const ValueKey('online-home'),
              child: _home(context, session)),
          if (path != null)
            _OnlinePage(
              key: ValueKey((visit, path)),
              animate: animate,
              child: _comicOpen
                  ? OnlineComic(
                      key: _comic,
                      connection: session,
                      bookKey: _bookKey!,
                      onClose: _backToShelf)
                  : OnlineSurface(
                      key: _surface,
                      connection: session,
                      path: path,
                      version: _version,
                      onClose: _backToShelf),
            ),
        ],
        onDidRemovePage: (page) {
          if (session.isCurrent(visit) &&
              page.key == ValueKey((visit, _path)) &&
              _path != null) {
            _backToShelf();
          }
        },
      ),
    );
  }

  Widget _home(BuildContext context, OnlineConnection session) {
    final t = L10n.of(context);
    final wide = MediaQuery.sizeOf(context).width >= 860;
    final items = <(String, IconData, String)>[
      ('/', Icons.library_books_outlined, t.navBarBookshelf),
      if (_appearance.showStatistics)
        ('/statistics', Icons.bar_chart_outlined, t.navBarStatistics),
      if (_appearance.showAi) ('/ai', Icons.auto_awesome_outlined, t.navBarAI),
      if (_appearance.showNotes)
        ('/notes', Icons.sticky_note_2_outlined, t.navBarNotes),
      ('/settings', Icons.settings_outlined, t.navBarSettings),
    ];
    void open(int index) {
      if (index > 0) _openPage(items[index].$1);
    }

    final overlay = !wide && _appearance.autoHideBottomBar;
    final shelf = OnlineShelf(
        overlayNavigation: overlay,
        connection: session,
        books: _books,
        onRefresh: _reload,
        onOpenBook: _openBook,
        onManage: () => _openPage('/'));
    return Scaffold(
      extendBody: overlay,
      appBar: AppBar(
        title:
            Text(t.cloudCurrent, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
              tooltip: t.bookshelfAddBooks,
              onPressed: () => _intake.currentState?.pickFiles(),
              icon: const Icon(Icons.add)),
          PopupMenuButton<_Choice>(
            tooltip: t.onlineLibraryMenu,
            onSelected: _change,
            itemBuilder: (_) => [
              PopupMenuItem(value: _Choice.account, child: Text(t.cloudChange)),
              PopupMenuItem(value: _Choice.local, child: Text(t.onlineReturn)),
              PopupMenuItem(value: _Choice.logout, child: Text(t.cloudSignOut)),
            ],
          ),
        ],
      ),
      body: wide
          ? Row(children: [
              NavigationRail(
                scrollable: true,
                selectedIndex: 0,
                onDestinationSelected: open,
                labelType: NavigationRailLabelType.all,
                destinations: [
                  for (final item in items)
                    NavigationRailDestination(
                        icon: Icon(item.$2), label: Text(item.$3))
                ],
              ),
              Expanded(child: shelf),
            ])
          : NotificationListener<ScrollUpdateNotification>(
              onNotification: (event) {
                if (event.depth == 0 &&
                    _appearance.autoHideBottomBar &&
                    event.metrics.axis == Axis.vertical) {
                  // Direction-only notifications can occur before the
                  // list reaches the threshold, then never fire again.
                  final delta = event.scrollDelta ?? 0;
                  final down = delta > 0 &&
                      event.metrics.pixels > 80 &&
                      event.metrics.extentAfter > 80;
                  if (delta != 0 && down != _scrollingDown) {
                    setState(() => _scrollingDown = down);
                  }
                }
                return false;
              },
              child: shelf),
      bottomNavigationBar: wide
          ? null
          : AnimatedSlide(
              offset: _scrollingDown && _appearance.autoHideBottomBar
                  ? const Offset(0, 1)
                  : Offset.zero,
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 150),
              child: IgnorePointer(
                  ignoring: _scrollingDown && overlay,
                  child: NavigationBar(
                    selectedIndex: 0,
                    onDestinationSelected: open,
                    destinations: [
                      for (final item in items)
                        NavigationDestination(
                            icon: Icon(item.$2), label: item.$3)
                    ],
                  ))),
    );
  }
}

class _OnlinePage extends Page<void> {
  const _OnlinePage({super.key, required this.animate, required this.child});
  final Widget child;
  final bool animate;

  @override
  Route<void> createRoute(BuildContext context) => PageRouteBuilder<void>(
        settings: this,
        transitionDuration:
            animate ? const Duration(milliseconds: 150) : Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (context, _, __) =>
            (ModalRoute.settingsOf(context)! as _OnlinePage).child,
        transitionsBuilder: (_, opacity, __, child) =>
            FadeTransition(opacity: opacity, child: child),
      );
}
