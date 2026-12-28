import 'dart:async';

import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:anx_reader/utils/webView/in_app_epub_webview_controller.dart';
import 'package:anx_reader/utils/webView/linux_epub_webview.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Single entry widget that picks InAppWebView or Linux CEF.
class EpubWebView extends StatelessWidget {
  const EpubWebView({
    super.key,
    required this.url,
    required this.onWebViewCreated,
    required this.onRendererLost,
    this.onLoadStop,
    this.onConsoleMessage,
    this.initialSettings,
    this.contextMenu,
  });

  final String url;
  final VoidCallback onRendererLost;
  final FutureOr<void> Function(EpubWebViewController controller)
      onWebViewCreated;
  final void Function(EpubWebViewController controller, Uri? url)? onLoadStop;
  final void Function(
          InAppWebViewController controller, ConsoleMessage message)?
      onConsoleMessage;
  final InAppWebViewSettings? initialSettings;
  final ContextMenu? contextMenu;

  @override
  Widget build(BuildContext context) {
    if (WindowsWebView.current == null && AnxPlatform.isLinux) {
      return LinuxEpubWebView(
        url: url,
        onWebViewCreated: onWebViewCreated,
        onLoadStop: onLoadStop,
      );
    }

    late InAppEpubWebViewController wrapped;
    return LibraryWebView(
        builder: (environment) => InAppWebView(
              webViewEnvironment: environment,
              initialUrlRequest: URLRequest(url: WebUri(url)),
              initialSettings: initialSettings,
              onRenderProcessGone: (_, __) => onRendererLost(),
              onProcessFailed: (_, failure) {
                if (webPageExited(failure)) onRendererLost();
              },
              contextMenu: contextMenu,
              onWebViewCreated: (controller) {
                wrapped = InAppEpubWebViewController(controller);
                onWebViewCreated(wrapped);
              },
              onLoadStop: (controller, uri) {
                onLoadStop?.call(wrapped, uri);
              },
              onConsoleMessage: onConsoleMessage,
            ));
  }
}
