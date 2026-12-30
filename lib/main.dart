import 'dart:async';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'dart:io';

import 'package:anx_reader/utils/platform_utils.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/window_geometry.dart';
import 'package:anx_reader/page/home_page.dart';
import 'package:anx_reader/page/online/online_library.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:anx_reader/page/migration_page.dart';
import 'package:anx_reader/page/reading_page.dart' show epubPlayerKey;
import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:anx_reader/service/network/http_proxy_overrides.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/service/tts/online_library_audio.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/utils/get_path/macos_migration.dart';
import 'package:anx_reader/utils/get_path/storage_migration.dart';
import 'package:anx_reader/utils/color_scheme.dart';
import 'package:anx_reader/widgets/reading_page/reader_keyboard.dart';
import 'package:anx_reader/utils/error/common.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/window_position_validator.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show MethodChannel, PlatformException, MissingPluginException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/service/initialization_check.dart';
import 'package:anx_reader/service/receive_file/windows_file_events.dart';
import 'package:heroine/heroine.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:provider/provider.dart' as provider;
import 'package:window_manager/window_manager.dart';
import 'package:webview_cef/webview_cef.dart' as cef;

final navigatorKey = GlobalKey<NavigatorState>();
late AudioHandler audioHandler;
final heroineController = HeroineController();

/// Whether desktop data migration is needed (checked at startup)
bool _needsMigration = false;
MigrationCheckResult? _migrationCheckResult;

Future<void> initAudioService() async {
  audioHandler = await AudioService.init(
    builder: () => LibraryWorkspace.onlineLibrary
        ? OnlineLibraryAudio.instance
        : TtsHandler(),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'com.anx.reader.tts.channel.audio',
      androidNotificationChannelName: 'ANX Reader TTS',
      // Keep the media service eligible to resume from the lock screen
      // after a transient focus loss. Stop/end still tears it down.
      androidStopForegroundOnPause: false,
    ),
  );
}

const _libraryProcess = MethodChannel('com.anxcye.anx_reader/library');

Future<bool> libraryProcessMatches() async {
  try {
    final active =
        await _libraryProcess.invokeMethod<String>('launchLibraryScope');
    // A cold start without a working WebView must still allow sign-out
    // from a damaged online selection. OnlineLibrary blocks its content.
    return active == LibraryWorkspace.scope ||
        (active == null && LibraryWorkspace.scope == 'invalid-selection');
  } on PlatformException {
    return false;
  } on MissingPluginException {
    return false;
  }
}

Future<void> main([List<String> arguments = const []]) async {
  WidgetsFlutterBinding.ensureInitialized();
  arguments = [...arguments, ...await WindowsFileEvents.initialize()];
  await LibraryWorkspace.startApplication();
  if (AnxPlatform.isAndroid) {
    if (!await libraryProcessMatches()) {
      // Android may recreate the Flutter engine without restarting its
      // process. No local or cloud data may open in the other profile.
      LibraryWorkspace.restartRequired.value = true;
      runApp(const MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: LibraryRestartGate(child: SizedBox.shrink()),
      ));
      return;
    }
    ReaderKeyboard.listen();
  }
  await Prefs().initPrefs();
  HttpOverrides.global = AnxHttpProxyOverrides();

  // Initialize desktop window with validated position
  if (AnxPlatform.isDesktop) {
    await initializeDesktopWindow();
  }

  if (AnxPlatform.isLinux) {
    await cef.WebviewManager().initialize();
  }

  // The online shell starts without opening the legacy cloud replica, local
  // database, background transfer loop, file server or local service profile.
  if (LibraryWorkspace.onlineLibrary) {
    await Future.wait([
      if (AnxPlatform.isAndroid) initAudioService(),
      InitializationCheck.init(),
    ]);
    runApp(ProviderScope(child: MyApp(launchArguments: arguments)));
    return;
  }

  // Warm up pdfrx/PDFium asynchronously so system font scanning never blocks
  // the splash screen before runApp(); PDF entry points await initialization
  // lazily if opened before warmup finishes.
  unawaited(
    pdfrxFlutterInitialize().catchError((Object e, StackTrace s) {
      debugPrint('pdfrxFlutterInitialize failed: $e\n$s');
    }),
  );

  // Check if migration is needed before initializing paths
  if (AnxPlatform.isMacOS) {
    _migrationCheckResult = await checkMigrationNeeded();
    _needsMigration = _migrationCheckResult?.needsMigration ?? false;
  } else if (AnxPlatform.isWindows) {
    _migrationCheckResult = pendingStorageMove();
    _needsMigration = _migrationCheckResult?.needsMigration ?? false;
  }

  // If no migration needed, initialize paths normally
  if (!_needsMigration) {
    await initBasePath();
    await AnxLog.init();
    AnxError.init();
    await DBHelper().initDB();
  }

  Server().start();

  await Future.wait([initAudioService(), InitializationCheck.init()]);

  runApp(
    ProviderScope(
      child: MyApp(launchArguments: arguments),
    ),
  );
}

/// Slider changes and playback checkpoints notify Prefs too. Only rebuild
/// the two application themes when a value they actually use changes.
class AppAppearance extends StatelessWidget {
  const AppAppearance({super.key, required this.builder});
  final Widget Function(BuildContext, Prefs, bool) builder;

  @override
  Widget build(BuildContext context) {
    final systemReduced = MediaQuery.disableAnimationsOf(context);
    return provider.Selector<Prefs, (Locale?, ThemeMode, Color, bool, bool)>(
      selector: (_, p) =>
          (p.locale, p.themeMode, p.themeColor, p.trueDarkMode, p.eInkMode),
      builder: (context, values, _) => builder(context, Prefs(),
          !LibraryWorkspace.onlineLibrary && values.$5 || systemReduced),
    );
  }
}

class MyApp extends ConsumerStatefulWidget {
  const MyApp({super.key, this.launchArguments = const []});

  final List<String> launchArguments;

  @override
  ConsumerState<ConsumerStatefulWidget> createState() => _MyAppState();
}

/// Waiting for the PDF queue also covers an earlier background save which
/// has already removed its snapshot from the reader.
Future<void> flushReadingBeforeWindowClose() async {
  final pdf = PdfPersistenceCoordinator.instance;
  final epub = epubPlayerKey.currentState;
  await Future.wait([
    if (epub != null) epub.saveReadingProgress(cacheChapter: false),
    pdf.flushAll().then((result) {
      if (!result.allSucceeded) throw StateError('PDF save incomplete');
    }),
  ]);
}

class _MyAppState extends ConsumerState<MyApp>
    with WidgetsBindingObserver, WindowListener {
  final _geometry = WindowGeometry();
  static const Locale _englishFallbackLocale = Locale('en');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    windowManager.addListener(this);
    if (AnxPlatform.isDesktop) windowManager.addListener(_geometry);
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    if (AnxPlatform.isDesktop) windowManager.removeListener(_geometry);
    _geometry.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  bool _closing = false;

  @override
  Future<void> onWindowClose() async {
    if (_closing) return;
    _closing = true;
    if (LibraryWorkspace.onlineLibrary) {
      final confirmed = await onlineLibraryKey.currentState?.prepareClose();
      if (confirmed == false) {
        _closing = false;
        return;
      }
    }
    // 关闭窗口时先立即隐藏窗口：原先要等 Server/WebView2/数据库全部释放完
    // 才真正关闭窗口，期间窗口会长时间「无响应」（实测十几秒）。
    // 现在每一步都带超时兜底，任何一步卡住都不再拖住关闭流程。
    final saving = runWindowCloseStep(
        'save window bounds', _geometry.flush, const Duration(seconds: 2));
    await runWindowCloseStep(
        'hide window', () => windowManager.hide(), const Duration(seconds: 2));
    await saving;

    if (LibraryWorkspace.onlineLibrary) {
      // Detach the authenticated view and invalidate outstanding requests
      // before releasing its WebView2 profile.
      onlineLibraryKey.currentState?.stop();
      await runWindowCloseStep('detach cloud view',
          () => WidgetsBinding.instance.endOfFrame, const Duration(seconds: 1));
    } else if (!_needsMigration) {
      await runWindowCloseStep('save reading progress',
          flushReadingBeforeWindowClose, const Duration(seconds: 3));
    }

    final windows = WindowsWebView.current;
    if (windows != null) {
      await runWindowCloseStep('dispose webview environment', windows.close,
          const Duration(seconds: 5));
    }

    if (!LibraryWorkspace.onlineLibrary) {
      await runWindowCloseStep('stop local server', () => Server().stop(),
          const Duration(seconds: 3));
    }

    if (AnxPlatform.isLinux) {
      await runWindowCloseStep('quit CEF webview manager',
          () => cef.WebviewManager().quit(), const Duration(seconds: 5));
    }

    if (!LibraryWorkspace.onlineLibrary) {
      await runWindowCloseStep(
          'close database', () => DBHelper.close(), const Duration(seconds: 3));
    }

    final destroyed = await runWindowCloseStep('destroy window',
        () => windowManager.destroy(), const Duration(seconds: 3));
    if (!destroyed) {
      // 兜底：连窗口销毁都超时的话，直接结束进程，避免应用关不掉
      AnxLog.warning('onWindowClose: forcing exit');
      exit(0);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_needsMigration &&
        !LibraryWorkspace.onlineLibrary &&
        state == AppLifecycleState.resumed &&
        AnxPlatform.isIOS) {
      Server().start();
    }
  }

  @override
  Widget build(BuildContext context) {
    return provider.MultiProvider(
      providers: [
        provider.ChangeNotifierProvider(
          create: (_) => Prefs(),
        ),
      ],
      child: AppAppearance(
        builder: (context, prefsNotifier, reduced) {
          return MaterialApp(
            debugShowCheckedModeBanner: false,
            scrollBehavior: AnxPlatform.isAndroid
                ? const MaterialScrollBehavior()
                : ScrollConfiguration.of(context)
                    .copyWith(physics: const BouncingScrollPhysics()),
            navigatorObservers: [heroineController],
            themeAnimationDuration:
                reduced ? Duration.zero : kThemeAnimationDuration,
            builder: (context, child) => MediaQuery(
                data:
                    MediaQuery.of(context).copyWith(disableAnimations: reduced),
                child: LibraryRestartGate(child: child!)),
            navigatorKey: navigatorKey,
            locale: prefsNotifier.locale,
            localeListResolutionCallback: _resolveLocale,
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            title: 'Anx Reader',
            themeMode: prefsNotifier.themeMode,
            theme: colorSchema(prefsNotifier, context, Brightness.light,
                reducedMotion: reduced),
            darkTheme: colorSchema(prefsNotifier, context, Brightness.dark,
                reducedMotion: reduced),
            home: LibraryWorkspace.onlineLibrary
                ? OnlineLibrary(
                    key: onlineLibraryKey,
                    launchArguments: widget.launchArguments)
                : _needsMigration
                    ? _MigrationWrapper(
                        migrationCheckResult: _migrationCheckResult!,
                        launchArguments: widget.launchArguments)
                    : HomePage(launchArguments: widget.launchArguments),
          );
        },
      ),
    );
  }

  Locale _resolveLocale(
    List<Locale>? preferredLocales,
    Iterable<Locale> supportedLocales,
  ) {
    if (preferredLocales == null || preferredLocales.isEmpty) {
      return _englishFallbackLocale;
    }

    final Locale resolvedLocale = basicLocaleListResolution(
      preferredLocales,
      supportedLocales,
    );

    final bool hasMatch = preferredLocales.any((Locale preferredLocale) {
      return supportedLocales.any((Locale supportedLocale) {
        if (preferredLocale.languageCode != supportedLocale.languageCode) {
          return false;
        }

        final String? preferredCountryCode = preferredLocale.countryCode;
        final String? supportedCountryCode = supportedLocale.countryCode;

        return preferredCountryCode == null ||
            supportedCountryCode == null ||
            preferredCountryCode == supportedCountryCode;
      });
    });

    return hasMatch ? resolvedLocale : _englishFallbackLocale;
  }
}

/// Widget that wraps the desktop migration flow.
/// Shows MigrationPage during migration, then navigates to HomePage.
class _MigrationWrapper extends StatefulWidget {
  final MigrationCheckResult migrationCheckResult;

  final List<String> launchArguments;
  const _MigrationWrapper(
      {required this.migrationCheckResult, required this.launchArguments});

  @override
  State<_MigrationWrapper> createState() => _MigrationWrapperState();
}

class _MigrationWrapperState extends State<_MigrationWrapper> {
  bool _migrationComplete = false;

  Future<void> _onMigrationComplete(bool migrationSucceeded) async {
    // When migration fails, keep all document/database/log paths anchored to
    // the original intact Documents root instead of opening a partial target.
    if (AnxPlatform.isMacOS) macosUseLegacyDocumentsPath = !migrationSucceeded;

    // Initialize paths and DB after migration decision
    await initBasePath();
    await AnxLog.init();
    AnxError.init();
    await DBHelper().initDB();

    _needsMigration = false;
    if (mounted) {
      setState(() {
        _migrationComplete = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_migrationComplete) {
      return HomePage(launchArguments: widget.launchArguments);
    }
    return MigrationPage(
      initialCheckResult: widget.migrationCheckResult,
      onMigrationComplete: _onMigrationComplete,
    );
  }
}

/// Keep the old navigation tree mounted for shutdown, but exclude it from
/// touch, keyboard focus, semantics and painting until the process restarts.
class LibraryRestartGate extends StatelessWidget {
  const LibraryRestartGate({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
      valueListenable: LibraryWorkspace.restartRequired,
      child: child,
      builder: (context, restart, content) {
        final t = L10n.of(context);
        return Stack(fit: StackFit.expand, children: [
          ExcludeFocus(
              excluding: restart,
              child: Offstage(offstage: restart, child: content)),
          if (restart)
            Material(
                child: SafeArea(
                    child: Center(
                        child: SingleChildScrollView(
                            padding: const EdgeInsets.all(28),
                            child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.restart_alt_outlined,
                                      size: 40),
                                  const SizedBox(height: 16),
                                  Text(t.cloudReopen,
                                      textAlign: TextAlign.center,
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleMedium),
                                  if (AnxPlatform.isAndroid)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 16),
                                      child: FilledButton(
                                        onPressed: () =>
                                            _libraryProcess.invokeMethod<void>(
                                                'finishLibrarySwitch'),
                                        child: Text(t.close),
                                      ),
                                    ),
                                  if (LibraryWorkspace.revokePending)
                                    Padding(
                                        padding: const EdgeInsets.only(top: 12),
                                        child: Text(t.cloudRevokePending,
                                            textAlign: TextAlign.center)),
                                ]))))),
        ]);
      });
}
