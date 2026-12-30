import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:anx_reader/service/sync/cloud/online_visit.dart';
import 'package:anx_reader/service/tts/online_library_audio.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:dio/dio.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'online_export.dart';
import 'online_reader_controls.dart';

/// Paths are constructed by the shelf. Only the trusted application document
/// can speak to the host. A child book frame is never a host controller.
Uri onlinePageUri(String base, String path, {String? version}) {
  final uri = Uri.parse(base + path);
  if (!CloudSyncClient.isValidServerUrl(base) ||
      !path.startsWith('/') ||
      path.startsWith('//') ||
      uri.origin != Uri.parse(base).origin ||
      uri.hasFragment ||
      uri.hasQuery) {
    throw ArgumentError('Invalid library page');
  }
  return uri.replace(queryParameters: {
    'anxClient': '1',
    if (version != null) 'sha': version,
  });
}

bool onlineApplicationPage(Uri server, Uri? target) {
  if (target == null ||
      !target.hasAuthority ||
      target.userInfo.isNotEmpty ||
      target.scheme != server.scheme ||
      target.origin != server.origin) {
    return false;
  }
  final path = target.path;
  final root = Uri.parse(server.origin).resolve(server.path).path;
  return path == root ||
      const ['/', '/settings', '/ai', '/statistics', '/notes'].contains(path) ||
      RegExp(r'^/read/[^/]+$').hasMatch(path);
}

bool onlineMessageSource(Uri server, JavaScriptHandlerFunctionData data) =>
    data.isMainFrame &&
    data.origin.hasAuthority &&
    data.origin.scheme == server.scheme &&
    data.origin.origin == server.origin &&
    onlineApplicationPage(server, data.requestUrl);

class OnlineSurface extends StatefulWidget {
  const OnlineSurface(
      {super.key,
      required this.connection,
      required this.path,
      required this.onClose,
      this.version,
      this.visitFactory});
  final OnlineConnection connection;
  final String path;
  final String? version;
  @visibleForTesting
  final OnlineVisit Function(
      bool Function() current, void Function(Object) fail)? visitFactory;
  final VoidCallback onClose;

  @override
  State<OnlineSurface> createState() => OnlineSurfaceState();
}

class OnlineSurfaceState extends State<OnlineSurface> {
  late final _connection = widget.connection;
  late final _epoch = _connection.epoch;
  late final _url = onlinePageUri(_connection.client.baseUrl, widget.path,
      version: widget.version);
  OnlineVisit? _visit;
  WebViewEnvironment? _environment;
  InAppWebViewController? _controller;
  Map<String, dynamic>? _bars;
  bool _ready = false, _failed = false, _closing = false;
  Timer? _timeout;
  Completer<bool>? _checkpoint;
  int _load = 0, _checkpointId = 0;
  bool _exporting = false;
  DateTime? _pickerStarted;
  bool get picking =>
      _exporting ||
      _pickerStarted != null &&
          DateTime.now().difference(_pickerStarted!) <
              const Duration(seconds: 8);
  void returnedFromPicker() => _pickerStarted = null;
  Future<void>? _release;

  bool get _active => mounted && !_closing && _connection.isCurrent(_epoch);

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    final attempt = ++_load;
    bool current() => attempt == _load && _active;
    final old = _visit;
    if (old != null) unawaited(OnlineLibraryAudio.instance.detach(this));
    _visit = null;
    _controller = null;
    _timeout?.cancel();
    if (_failed) setState(() => _failed = false);
    try {
      await _discard(old);
      if (!current()) return;
      if (widget.visitFactory == null && AnxPlatform.isWindows) {
        final windows = WindowsWebView.current;
        if (windows == null) throw StateError('WebView2 unavailable');
        if (!mounted || !await windows.prepare(context) || !current()) {
          throw StateError('WebView2 unavailable');
        }
        _environment = windows.ready;
        if (!current() || windows.ready != _environment) return;
      }
      void onFailure(Object error) {
        if (current()) _failure(error);
      }

      final visit = _visit = widget.visitFactory?.call(current, onFailure) ??
          OnlineVisit(
            _connection.client,
            environment: _environment,
            isCurrent: current,
            onFailure: onFailure,
          );
      await visit.open();
      if (!current()) return;
      _timeout = Timer(const Duration(seconds: 25), () {
        if (current() && !_ready) _failure();
      });
      setState(() {});
    } catch (error) {
      if (current()) _failure(error);
    }
  }

  void _failure([Object? error]) {
    if (!_active) return;
    _timeout?.cancel();
    _finishCheckpoint(false);
    unawaited(OnlineLibraryAudio.instance.detach(this));
    if (error is CloudAuthRevokedException || error is DioException) {
      _connection.fail(error!, epoch: _epoch);
    }
    if (!_active) return;
    _load++;
    setState(() {
      _ready = false;
      _failed = true;
      _bars = null;
      _controller = null;
    });
    unawaited(_discard(_visit));
  }

  Future<void> _discard(OnlineVisit? visit) async {
    try {
      await visit?.close();
    } catch (_) {
      // The view is no longer reachable and its profile is isolated.
      // A retry invalidates this generation and must verify a new cookie.
      debugPrint('Cloud view session cleanup was not confirmed');
    }
  }

  void _finishCheckpoint(bool success) {
    final pending = _checkpoint;
    if (pending != null && !pending.isCompleted) pending.complete(success);
  }

  Future<bool> checkpoint() async {
    if (!_active || !_ready) return true;
    final pending = _checkpoint;
    if (pending != null) return pending.future;
    final result = _checkpoint = Completer<bool>();
    final id = ++_checkpointId;
    try {
      unawaited(_command('checkpoint($id)'));
      return await result.future.timeout(const Duration(seconds: 29),
          onTimeout: () {
        if (!result.isCompleted) result.complete(false);
        return false;
      });
    } finally {
      _checkpoint = null;
    }
  }

  Future<void> release() => _release ??= _detach();

  Future<void> _detach() async {
    _closing = true;
    _timeout?.cancel();
    _finishCheckpoint(false);
    try {
      await OnlineLibraryAudio.instance.detach(this);
    } finally {
      await _discard(_visit);
    }
  }

  void _leave() {
    if (!_active) return;
    _closing = true;
    _timeout?.cancel();
    unawaited(OnlineLibraryAudio.instance.detach(this));
    widget.onClose();
  }

  Future<void> _command(String method) async {
    final controller = _controller;
    if (!_active || !_ready || controller == null) return;
    try {
      await controller.evaluateJavascript(
          source: 'window.__anxOnline?.$method');
    } catch (_) {
      if (identical(controller, _controller)) _failure();
    }
  }

  void _back() {
    if (!_ready) return _leave();
    unawaited(_command('back()'));
  }

  Future<bool> _openExternal(Object? value) async {
    if (value is! String || value.length > 8192) return false;
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !const ['https', 'http'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return false;
    }
    try {
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  Future<bool> _export(int attempt, Map message) async {
    bool current() => attempt == _load && _active && _ready;
    if (_exporting || !current()) return false;
    _exporting = true;
    try {
      return await exportOnlineFile(_connection, message, current);
    } catch (error) {
      if (current() &&
          (error is DioException || error is CloudAuthRevokedException)) {
        _connection.fail(error, epoch: _epoch);
      }
      return false;
    } finally {
      _exporting = false;
    }
  }

  FutureOr<bool> _receive(int attempt, JavaScriptHandlerFunctionData data) {
    if (attempt != _load ||
        !_active ||
        _visit?.ready != true ||
        !onlineMessageSource(_url, data) ||
        data.args.length != 1) {
      return false;
    }
    final message = data.args.first;
    if (message is! Map) return false;
    switch (message['type']) {
      case 'ready':
        final client = _connection.client;
        if (message['deviceId'] != client.deviceId ||
            message['libraryId'] != client.libraryId ||
            message['generation'] != client.generation) {
          _connection.fail(const CloudAuthRevokedException(), epoch: _epoch);
          return false;
        }
        _timeout?.cancel();
        setState(() => _ready = true);
        return true;
      case 'revoked':
      case 'changed':
        _connection.fail(const CloudAuthRevokedException(), epoch: _epoch);
        return true;
      case 'offline':
        _connection.disconnect();
        return true;
    }
    if (!_ready) return false;
    switch (message['type']) {
      case 'reader':
        final state = message['state'];
        if (state != null &&
            (state is! Map ||
                !const ['epub', 'pdf'].contains(state['format']))) {
          return false;
        }
        setState(() {
          _bars = state is Map ? Map<String, dynamic>.from(state) : null;
        });
        return true;
      case 'export':
        return _export(attempt, message);
      case 'speech':
        return OnlineLibraryAudio.instance.receive(this, message,
            current: () => attempt == _load && _active && _ready,
            emit: (event) => _command('speech(${jsonEncode(event)})'));
      case 'external':
        return _openExternal(message['url']);
      case 'flushed':
        if (message['id'] != _checkpointId || _checkpoint == null) return false;
        _finishCheckpoint(message['ok'] == true);
        return true;
      case 'close':
        _finishCheckpoint(true);
        _leave();
        return true;
      default:
        return false;
    }
  }

  @override
  void dispose() {
    unawaited(release());
    super.dispose();
  }

  Widget _document(int attempt) {
    return InAppWebView(
      key: ValueKey(attempt),
      webViewEnvironment: _environment,
      initialUrlRequest: URLRequest(url: WebUri.uri(_url)),
      initialSettings: InAppWebViewSettings(
        useShouldOverrideUrlLoading: true,
        javaScriptBridgeForMainFrameOnly: true,
        javaScriptHandlersForMainFrameOnly: true,
        pluginScriptsForMainFrameOnly: true,
        allowContentAccess: false,
        allowFileAccess: false,
        allowFileAccessFromFileURLs: false,
        allowUniversalAccessFromFileURLs: false,
        supportZoom: false,
        javaScriptCanOpenWindowsAutomatically: false,
        supportMultipleWindows: false,
        thirdPartyCookiesEnabled: false,
      ),
      onWebViewCreated: (controller) {
        if (attempt != _load || !_active) return;
        _controller = controller;
        controller.addJavaScriptHandler(
          handlerName: 'anxOnline',
          callback: (JavaScriptHandlerFunctionData data) =>
              _receive(attempt, data),
        );
      },
      onShowFileChooser: (_, request) {
        if (!_active || !_ready || _load != attempt) {
          return ShowFileChooserResponse(handledByClient: true);
        }
        // Android starts another Activity for the picker. Let the platform
        // supply its content URI to this exact document on resume.
        _pickerStarted = DateTime.now();
        return ShowFileChooserResponse(handledByClient: false);
      },
      shouldOverrideUrlLoading: (_, action) async {
        if (action.isForMainFrame == false) return NavigationActionPolicy.ALLOW;
        return _active &&
                attempt == _load &&
                onlineApplicationPage(_url, action.request.url)
            ? NavigationActionPolicy.ALLOW
            : NavigationActionPolicy.CANCEL;
      },
      onReceivedError: (_, request, error) {
        if (request.isForMainFrame == true &&
            attempt == _load &&
            error.type != WebResourceErrorType.CANCELLED) {
          _failure();
        }
      },
      onReceivedHttpError: (_, request, response) {
        if (request.isForMainFrame == true && attempt == _load) _failure();
      },
      onRenderProcessGone: (_, __) {
        if (attempt == _load) _failure();
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _back();
      },
      child: Scaffold(
        body: SafeArea(
          child: Stack(fit: StackFit.expand, children: [
            if (!_failed && _visit?.ready == true) _document(_load),
            if (!_ready)
              ColoredBox(
                color: Theme.of(context).colorScheme.surface,
                child: Column(children: [
                  Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: IconButton(
                          tooltip: t.onlineBackToShelf,
                          onPressed: _leave,
                          icon: const Icon(Icons.arrow_back))),
                  Expanded(
                      child: Center(
                          child: _failed
                              ? SingleChildScrollView(
                                  padding: const EdgeInsets.all(24),
                                  child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(t.onlineWebViewFailed,
                                            textAlign: TextAlign.center),
                                        const SizedBox(height: 16),
                                        FilledButton(
                                            onPressed: _open,
                                            child: Text(t.commonRetry)),
                                      ]))
                              : const CircularProgressIndicator())),
                ]),
              ),
            if (_ready && _bars != null)
              OnlineReaderControls(
                  state: _bars!,
                  onAction: (action, value) {
                    unawaited(_command(
                        'action(${jsonEncode(action)},${jsonEncode(value)})'));
                  }),
          ]),
        ),
      ),
    );
  }
}
