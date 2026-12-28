import 'dart:async';

import 'package:anx_reader/main.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:anx_reader/utils/webView/in_app_epub_webview_controller.dart';
import 'package:anx_reader/utils/webView/linux_epub_webview.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

typedef AnxHeadlessCreatedCallback = void Function(
    EpubWebViewController controller);
typedef AnxHeadlessLoadStopCallback = void Function(
    EpubWebViewController controller, Uri? url);
typedef AnxHeadlessConsoleCallback = void Function(
    EpubWebViewController controller, String message,
    {required bool isError});
typedef AnxHeadlessLoadErrorCallback = void Function(
    EpubWebViewController controller, Uri? url, int code, String message);

/// Headless (or offstage) webview for import/search.
///
/// Callers only see [EpubWebViewController] — Linux uses an offstage CEF
/// view; other platforms use HeadlessInAppWebView (with overlay fallback).
class AnxHeadlessWebView {
  HeadlessInAppWebView? _headlessWebView;
  OverlayEntry? _overlayEntry;
  EpubWebViewController? _controller;

  final String initialUrl;
  final InAppWebViewSettings? initialSettings;
  final AnxHeadlessCreatedCallback? onWebViewCreated;
  final AnxHeadlessLoadStopCallback? onLoadStop;
  final AnxHeadlessConsoleCallback? onConsoleMessage;
  final AnxHeadlessLoadErrorCallback? onLoadError;
  final AnxHeadlessLoadErrorCallback? onLoadHttpError;
  bool _disposed = false;
  WindowsWebView? _profile;

  void _onProfileChanged() {
    if (_profile?.active == false) {
      unawaited(dispose().catchError((Object error) {
        AnxLog.warning(
            'Closing background WebView2 failed (${error.runtimeType})');
      }));
    }
  }

  AnxHeadlessWebView({
    required this.initialUrl,
    this.initialSettings,
    this.onWebViewCreated,
    this.onLoadStop,
    this.onConsoleMessage,
    this.onLoadError,
    this.onLoadHttpError,
  });

  // Android terminates the host app if any view sharing a lost renderer
  // fails to handle the event. Finish this job through its normal error path.
  void _processFailed(InAppWebViewController raw, ProcessFailedDetail failure) {
    if (webPageExited(failure)) _rendererGone(raw);
  }

  void _rendererGone(InAppWebViewController raw) {
    if (_disposed) return;
    final controller = _controller ?? InAppEpubWebViewController(raw);
    try {
      onLoadError?.call(controller, null, -1, 'WebView renderer stopped');
    } finally {
      unawaited(dispose());
    }
  }

  Future<void> run() async {
    final windows = WindowsWebView.current;
    if (windows == null && AnxPlatform.isLinux) {
      _runLinuxCefOverlay();
      return;
    }
    if (AnxPlatform.isOhos) {
      _runInAppOverlay(null);
      return;
    }

    final environment = await windows?.ensureReady();
    if (_disposed) return;
    if (windows != null && windows.ready == null) {
      throw const WebView2Unavailable();
    }
    final view = HeadlessInAppWebView(
      webViewEnvironment: environment,
      initialUrlRequest: URLRequest(url: WebUri(initialUrl)),
      initialSettings: initialSettings,
      onRenderProcessGone: (raw, _) => _rendererGone(raw),
      onProcessFailed: _processFailed,
      onWebViewCreated: (controller) {
        final wrapped = InAppEpubWebViewController(controller);
        _controller = wrapped;
        onWebViewCreated?.call(wrapped);
      },
      onLoadStop: (controller, url) {
        final wrapped = _controller ?? InAppEpubWebViewController(controller);
        onLoadStop?.call(wrapped, url);
      },
      onConsoleMessage: (controller, message) {
        final wrapped = _controller ?? InAppEpubWebViewController(controller);
        onConsoleMessage?.call(
          wrapped,
          message.message,
          isError: message.messageLevel == ConsoleMessageLevel.ERROR,
        );
      },
      onLoadError: (controller, url, code, message) {
        final wrapped = _controller ?? InAppEpubWebViewController(controller);
        onLoadError?.call(wrapped, url, code, message);
      },
      onLoadHttpError: (controller, url, statusCode, description) {
        final wrapped = _controller ?? InAppEpubWebViewController(controller);
        onLoadHttpError?.call(wrapped, url, statusCode, description);
      },
    );
    _headlessWebView = view;
    _profile = windows;
    windows?.addListener(_onProfileChanged);
    try {
      await view.run();
    } catch (e) {
      AnxLog.info(
          "HeadlessInAppWebView failed to run, falling back to Overlay: $e");
      _headlessWebView = null;
      if (_disposed) return;
      if (windows != null && windows.ready != environment) {
        throw const WebView2Unavailable();
      }
      _runInAppOverlay(environment);
      return;
    }
    // On Windows dispose() does nothing while creation is still pending.
    if (_disposed && windows != null) await view.dispose();
  }

  void _runLinuxCefOverlay() {
    final context = navigatorKey.currentContext;
    if (context == null) {
      AnxLog.severe(
          "No context available for AnxHeadlessWebView Linux overlay");
      return;
    }

    _overlayEntry = OverlayEntry(
      builder: (context) => Offstage(
        offstage: true,
        child: SizedBox(
          width: 1,
          height: 1,
          child: LinuxEpubWebView(
            url: initialUrl,
            onWebViewCreated: (controller) {
              _controller = controller;
              onWebViewCreated?.call(controller);
            },
            onLoadStop: (controller, url) {
              onLoadStop?.call(controller, url);
            },
          ),
        ),
      ),
    );
    Overlay.of(context).insert(_overlayEntry!);
  }

  void _runInAppOverlay(WebViewEnvironment? environment) {
    final overlay = navigatorKey.currentState?.overlay;
    if (overlay == null) throw StateError('No overlay for import');
    _overlayEntry = OverlayEntry(
      builder: (context) {
        if (_disposed || WindowsWebView.current?.ready != environment) {
          return const SizedBox.shrink();
        }
        return Offstage(
          offstage: true,
          child: SizedBox(
            width: 1,
            height: 1,
            child: InAppWebView(
              webViewEnvironment: environment,
              initialUrlRequest: URLRequest(url: WebUri(initialUrl)),
              initialSettings: initialSettings,
              onRenderProcessGone: (raw, _) => _rendererGone(raw),
              onProcessFailed: _processFailed,
              onWebViewCreated: (controller) {
                final wrapped = InAppEpubWebViewController(controller);
                _controller = wrapped;
                onWebViewCreated?.call(wrapped);
              },
              onLoadStop: (controller, url) {
                final wrapped =
                    _controller ?? InAppEpubWebViewController(controller);
                onLoadStop?.call(wrapped, url);
              },
              onConsoleMessage: (controller, message) {
                final wrapped =
                    _controller ?? InAppEpubWebViewController(controller);
                onConsoleMessage?.call(
                  wrapped,
                  message.message,
                  isError: message.messageLevel == ConsoleMessageLevel.ERROR,
                );
              },
              onLoadError: (controller, url, code, message) {
                final wrapped =
                    _controller ?? InAppEpubWebViewController(controller);
                onLoadError?.call(wrapped, url, code, message);
              },
              onLoadHttpError: (controller, url, statusCode, description) {
                final wrapped =
                    _controller ?? InAppEpubWebViewController(controller);
                onLoadHttpError?.call(wrapped, url, statusCode, description);
              },
            ),
          ),
        );
      },
    );

    overlay.insert(_overlayEntry!);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _profile?.removeListener(_onProfileChanged);
    _profile = null;
    final view = _headlessWebView;
    _headlessWebView = null;
    if (_overlayEntry != null) {
      _overlayEntry?.remove();
      _overlayEntry = null;
    }
    _controller = null;
    await view?.dispose();
  }
}
