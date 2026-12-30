import 'dart:async';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:url_launcher/url_launcher.dart';

class WebView2Unavailable implements Exception {
  const WebView2Unavailable({this.missing = false});
  final bool missing;
  String message(L10n l) =>
      missing ? l.webview2NotInstalled : l.webview2StartFailed;
}

/// Windows uses the default browser profile if a view receives no environment.
/// The workspace is fixed for this process. A failed attempt can be retried,
/// but a closed or superseded environment must never be reused.
class WindowsWebView extends ChangeNotifier {
  static WindowsWebView? _current =
      AnxPlatform.isWindows ? WindowsWebView() : null;
  static WindowsWebView? get current => _current;
  @visibleForTesting
  static set current(WindowsWebView? value) => _current = value;

  final _scope = LibraryWorkspace.scope;
  bool _closed = false;
  int _attempt = 0;
  Future<WebViewEnvironment>? _pending;
  WebViewEnvironment? _ready;
  WebView2Unavailable? _failure;
  Future<bool?>? _prompt;

  bool get active =>
      !_closed &&
      !LibraryWorkspace.switching &&
      LibraryWorkspace.scope == _scope;
  WebViewEnvironment? get ready => active ? _ready : null;

  Future<WebViewEnvironment> ensureReady({BuildContext? startup}) {
    if (!active) return Future.error(const WebView2Unavailable());
    _failure = null;
    return _pending ??= _open(++_attempt, startup)
        .timeout(const Duration(seconds: 20))
        .onError((Object error, StackTrace stack) {
      // A timeout does not cancel native creation. Retire this attempt so
      // its late result is disposed even if a retry has already succeeded.
      _attempt++;
      _pending = null;
      if (error is! WebView2Unavailable) {
        AnxLog.warning('WebView2 startup failed (${error.runtimeType})');
      }
      final failure =
          error is WebView2Unavailable ? error : const WebView2Unavailable();
      _failure = failure;
      notifyListeners();
      throw failure;
    });
  }

  Future<WebViewEnvironment> _open(int attempt, BuildContext? startup) async {
    bool valid() => active && attempt == _attempt && (startup?.mounted ?? true);
    final version = await WebViewEnvironment.getAvailableVersion();
    if (!valid()) throw const WebView2Unavailable();
    if (version == null || version.isEmpty) {
      throw const WebView2Unavailable(missing: true);
    }
    final directory = await getAnxTempDir();
    // Never let WebView2 silently substitute its default profile when the
    // requested directory disappeared or is occupied by a regular file.
    if (!await directory.exists() || !valid()) throw const WebView2Unavailable();
    final environment = await WebViewEnvironment.create(
      settings: WebViewEnvironmentSettings(userDataFolder: directory.path),
    );
    if (!valid()) {
      await environment.dispose();
      throw const WebView2Unavailable();
    }
    _ready = environment;
    notifyListeners();
    return environment;
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    final environment = _ready;
    _ready = null;
    if (environment == null || !hasListeners) {
      notifyListeners();
      await environment?.dispose();
      return;
    }

    // The Windows platform view disposes its controller asynchronously.
    // Listen before notifying the widgets so even a fast exit is observed.
    final exited = Completer<void>();
    environment.onBrowserProcessExited = (detail) {
      if (exited.isCompleted) return;
      AnxLog.info(detail.kind == BrowserProcessExitKind.NORMAL
          ? 'onWindowClose: WebView2 exited normally'
          : 'onWindowClose: WebView2 exited unexpectedly');
      exited.complete();
    };
    try {
      notifyListeners();
      // The window has already been hidden. A normal frame request may be
      // suppressed, leaving all platform views mounted during engine teardown.
      final binding = WidgetsBinding.instance;
      binding.scheduleForcedFrame();
      await binding.endOfFrame.timeout(const Duration(seconds: 1),
          onTimeout: () {
        AnxLog.warning('onWindowClose: WebView2 detach frame timed out');
      });
      // Another process using the same profile can keep its browser alive.
      await exited.future.timeout(const Duration(seconds: 2), onTimeout: () {
        AnxLog.warning('onWindowClose: WebView2 exit timed out');
      });
    } finally {
      environment.onBrowserProcessExited = null;
      await environment.dispose();
    }
  }

  Future<bool> prepare(BuildContext context, {bool startup = false}) async {
    while (active && context.mounted) {
      try {
        await ensureReady(startup: startup ? context : null);
        return active;
      } on WebView2Unavailable catch (error) {
        if (!active ||
            !context.mounted ||
            (_prompt == null && ModalRoute.of(context)?.isCurrent == false)) {
          return false;
        }
        _prompt ??= showDialog<bool>(
          context: context,
          animationStyle: MediaQuery.disableAnimationsOf(context)
              ? AnimationStyle.noAnimation
              : null,
          builder: (context) => AlertDialog(
            scrollable: true,
            title: const Icon(Icons.info_outline),
            content: Text(error.message(L10n.of(context))),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(startup
                    ? L10n.of(context).navBarBookshelf
                    : L10n.of(context).commonCancel),
              ),
              if (error.missing) const _InstallWebView2(),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(L10n.of(context).commonRetry),
              ),
            ],
          ),
        ).whenComplete(() => _prompt = null);
        if (await _prompt != true) return false;
      }
    }
    return false;
  }
}

class _InstallWebView2 extends StatelessWidget {
  const _InstallWebView2();
  @override
  Widget build(BuildContext context) => TextButton(
        onPressed: () => launchUrl(
            Uri.parse(
                'https://developer.microsoft.com/en-us/microsoft-edge/webview2'),
            mode: LaunchMode.externalApplication),
        child: Text(L10n.of(context).webview2Install),
      );
}

// WebView2 can recover a GPU worker or a slow renderer on its own. Tear down
// the view only when the browser or the renderer for the main frame exited.
bool webPageExited(ProcessFailedDetail failure) =>
    failure.kind == ProcessFailedKind.BROWSER_PROCESS_EXITED ||
    failure.kind == ProcessFailedKind.RENDER_PROCESS_EXITED;

class WebViewInterrupted extends StatelessWidget {
  const WebViewInterrupted(
      {super.key, required this.onRetry, this.message, this.onBack, this.recovery});

  final VoidCallback onRetry;
  final String? message;
  final VoidCallback? onBack;
  final Widget? recovery;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(message ?? l.webPageInterrupted, textAlign: TextAlign.center),
          const SizedBox(height: 8),
          FilledButton.tonalIcon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh),
            label: Text(l.commonRetry),
          ),
          if (recovery != null) recovery!,
          if (onBack != null)
            TextButton(
              onPressed: onBack,
              child: Text(MaterialLocalizations.of(context).backButtonTooltip),
            ),
        ]),
      ),
    );
  }
}

/// Remove a failed view before offering to open its URL again. Never
/// repeat an external search or send a selection twice without a reader action.
class RetryableLibraryWebView extends StatefulWidget {
  const RetryableLibraryWebView(
      {super.key, required this.builder, this.onLost});

  final Widget Function(WebViewEnvironment?, VoidCallback) builder;
  final VoidCallback? onLost;

  @override
  State<RetryableLibraryWebView> createState() =>
      _RetryableLibraryWebViewState();
}

class _RetryableLibraryWebViewState extends State<RetryableLibraryWebView> {
  int _revision = 0;
  bool _failed = false;

  @override
  Widget build(BuildContext context) {
    if (_failed) {
      return WebViewInterrupted(onRetry: () => setState(() => _failed = false));
    }
    final revision = _revision;
    return LibraryWebView(
      builder: (environment) => widget.builder(environment, () {
        if (!mounted || revision != _revision) return;
        _revision++;
        setState(() => _failed = true);
        widget.onLost?.call();
      }),
    );
  }
}

/// Defer constructing the platform widget itself until its profile is ready.
class LibraryWebView extends StatefulWidget {
  const LibraryWebView({super.key, required this.builder});
  final Widget Function(WebViewEnvironment? environment) builder;

  @override
  State<LibraryWebView> createState() => _LibraryWebViewState();
}

class _LibraryWebViewState extends State<LibraryWebView> {
  final windows = WindowsWebView.current;

  @override
  void initState() {
    super.initState();
    windows?.ensureReady().ignore();
  }

  @override
  Widget build(BuildContext context) {
    final profile = windows;
    if (profile == null) return widget.builder(null);
    return ListenableBuilder(
      listenable: profile,
      builder: (context, _) {
        if (!profile.active) return const SizedBox.shrink();
        final environment = profile.ready;
        if (environment != null) return widget.builder(environment);
        final error = profile._failure;
        if (error == null) {
          return const Center(child: CircularProgressIndicator());
        }
        final l = L10n.of(context);
        return Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(error.message(l), textAlign: TextAlign.center),
              if (error.missing) const _InstallWebView2(),
              TextButton(
                onPressed: () => setState(() => profile.ensureReady().ignore()),
                child: Text(l.commonRetry),
              ),
            ]),
          ),
        );
      },
    );
  }
}
