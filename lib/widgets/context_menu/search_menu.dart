import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'package:url_launcher/url_launcher.dart';

void openFullScreenSearch(BuildContext context, String query) {
  // url_launcher on Windows sends even inAppWebView to the system browser.
  if (WindowsWebView.current == null) {
    launchUrl(Uri.parse(Prefs().selectedSearchEngine.buildUrl(query)),
        mode: LaunchMode.inAppWebView);
    return;
  }
  Navigator.of(context, rootNavigator: true).push(MaterialPageRoute<void>(
    fullscreenDialog: true,
    builder: (context) => Scaffold(
      appBar: AppBar(title: Text(L10n.of(context).contextMenuSearch)),
      body: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SearchMenu(
            query: query,
            decoration: const BoxDecoration(),
            axis: Axis.vertical),
      ]),
    ),
  ));
}

class SearchMenu extends StatefulWidget {
  const SearchMenu({
    super.key,
    this.onCollapse,
    required this.query,
    required this.decoration,
    required this.axis,
  });

  final VoidCallback? onCollapse;
  final String query;
  final BoxDecoration decoration;
  final Axis axis;

  @override
  State<SearchMenu> createState() => _SearchMenuState();
}

class _SearchMenuState extends State<SearchMenu> {
  late final String _url;
  InAppWebViewController? _webViewController;

  @override
  void initState() {
    super.initState();
    final engine = Prefs().selectedSearchEngine;
    _url = engine.buildUrl(widget.query);
  }

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: AnimatedSize(
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
        child: Container(
          height: widget.axis == Axis.vertical ? double.infinity : 350,
          width: widget.axis == Axis.vertical ? 300 : double.infinity,
          decoration: widget.decoration,
          padding: const EdgeInsets.all(8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${L10n.of(context).contextMenuSearch}: ${widget.query}',
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        overflow: TextOverflow.ellipsis,
                      ),
                      maxLines: 1,
                    ),
                  ),
                  IconButton(
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    icon: const Icon(Icons.refresh, size: 18),
                    onPressed: () {
                      _webViewController?.loadUrl(
                        urlRequest: URLRequest(url: WebUri(_url)),
                      );
                    },
                  ),
                  if (widget.onCollapse != null)
                    IconButton(
                      tooltip: L10n.of(context).aiHintCollapse,
                      onPressed: widget.onCollapse,
                      icon: const Icon(Icons.keyboard_arrow_up_rounded),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: RetryableLibraryWebView(
                      onLost: () => _webViewController = null,
                      builder: (environment, lost) => InAppWebView(
                            webViewEnvironment: environment,
                            onRenderProcessGone: (_, __) => lost(),
                            onProcessFailed: (_, failure) {
                              if (webPageExited(failure)) lost();
                            },
                            initialUrlRequest: URLRequest(url: WebUri(_url)),
                            initialSettings: InAppWebViewSettings(
                              isInspectable: kDebugMode,
                              mediaPlaybackRequiresUserGesture: false,
                              allowsInlineMediaPlayback: true,
                            ),
                            gestureRecognizers: <Factory<
                                OneSequenceGestureRecognizer>>{
                              Factory<OneSequenceGestureRecognizer>(
                                () => EagerGestureRecognizer(),
                              ),
                            },
                            onWebViewCreated: (controller) {
                              _webViewController = controller;
                            },
                          )),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
