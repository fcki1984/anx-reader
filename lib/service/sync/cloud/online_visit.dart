import 'dart:async';

import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'cloud_sync_client.dart';
import 'library_workspace.dart';

/// One WebView login for the selected online library. Share it between the
/// pages in that visit. Remove the views before closing their environment.
class OnlineVisit {
  OnlineVisit(
    this.client, {
    required this.isCurrent,
    required this.onFailure,
    WebViewEnvironment? environment,
  })  : _environment = environment,
        _platform = AnxPlatform.type,
        _now = DateTime.now,
        _injected = null;

  @visibleForTesting
  OnlineVisit.forTesting(
    this.client, {
    required this.isCurrent,
    required this.onFailure,
    CookieManager? cookies,
    WebViewEnvironment? environment,
    AnxPlatformEnum platform = AnxPlatformEnum.android,
    DateTime Function()? now,
  })  : _environment = environment,
        _platform = platform,
        _now = now ?? DateTime.now,
        _injected = cookies;

  final CloudSyncClient client;
  final bool Function() isCurrent;
  final void Function(Object error) onFailure;
  final WebViewEnvironment? _environment;
  final AnxPlatformEnum _platform;
  bool get _windows => _platform == AnxPlatformEnum.windows;
  final DateTime Function() _now;
  final CookieManager? _injected;
  late final String _scope = LibraryWorkspace.identity(client.config) ??
      (throw StateError('Missing cloud library identity'));
  late final _url = WebUri('${client.baseUrl}/api/auth/me');
  CookieManager? _manager;
  bool _androidVerified = false;
  String? _windowsProfile;
  bool _attemptedWrite = false;
  bool _closed = false;
  DateTime? _expires, _renewAt;
  Timer? _timer;
  final _cancel = CancelToken();
  Future<void>? _pending, _closing;

  // A platform write cannot be cancelled. Drain it and its cleanup before
  // installing a replacement, including a login to the very same workspace.
  static final _owners = <String, OnlineVisit>{};
  static Future<void> _changes = Future.value();

  static Future<void> _serialize(Future<void> Function() change) {
    final work = _changes.then((_) => change());
    _changes = work.catchError((Object _) {});
    return work;
  }

  bool get _current =>
      !_closed &&
      identical(_owners[_scope], this) &&
      isCurrent() &&
      (_injected != null ||
          (LibraryWorkspace.onlineLibrary &&
              LibraryWorkspace.owns(client.config))) &&
      (client.isCurrent?.call() ?? true);

  bool get ready => _current && (_expires?.isAfter(_now()) ?? false);

  void _check() {
    if (!_current) throw StateError('WebView visit changed');
  }

  Future<void> _prepare() async {
    if (_injected != null) return;
    if (_windows) {
      _windowsProfile = (await getAnxTempDir()).path;
    } else if (_platform == AnxPlatformEnum.android && _environment == null) {
      final scope = await const MethodChannel('com.anxcye.anx_reader/library')
          .invokeMethod<String>('isolatedWebViewScope');
      _androidVerified = scope == _scope;
    }
    // Ensure an isolated store exists before requesting a credential.
    await _verifyProfile();
  }

  Future<void> _verifyProfile() async {
    _cookies;
    if (_windows && _injected == null) {
      // This channel is bound to the named environment. Unlike the Windows
      // cookie manager, it cannot fall back to the default profile.
      if (!await _environment!
          .isInterfaceSupported(WebViewInterface.ICoreWebView2Environment)
          .timeout(const Duration(seconds: 5))) {
        throw StateError('WebView2 profile unavailable');
      }
    }
  }

  CookieManager get _cookies {
    if (_injected != null) return _injected;
    if (LibraryWorkspace.scope != _scope) {
      throw StateError('Cloud library changed');
    }
    if (_windows) {
      // The Windows plugin silently falls back to the default environment
      // for an unknown ID. Recheck before *every* platform call, even cleanup.
      final env = _environment;
      final path = env?.settings?.userDataFolder;
      if (env == null ||
          env.id.isEmpty ||
          !identical(WindowsWebView.current?.ready, env) ||
          path == null ||
          path != _windowsProfile) {
        throw StateError('No isolated WebView2 profile');
      }
      return _manager ??= CookieManager.instance(webViewEnvironment: env);
    }
    if (!_androidVerified) throw StateError('No isolated WebView profile');
    return _manager ??= CookieManager.instance();
  }

  /// Call before mounting a WebView. An opening failure is returned to the
  /// caller. A background renewal failure is reported through [onFailure].
  Future<void> open() {
    if (_closed || !isCurrent() || !(client.isCurrent?.call() ?? true)) {
      return Future.error(StateError('WebView visit closed'));
    }
    final previous = _owners[_scope];
    if (identical(previous, this)) return renewIfDue();
    final cleanup = previous?.close();
    _owners[_scope] = this;
    return _start(cleanup);
  }

  Future<void> renewIfDue() {
    if (!_current) return Future.error(StateError('WebView visit changed'));
    if (_pending != null) return _pending!;
    if (_renewAt?.isAfter(_now()) ?? false) return Future.value();
    return _start(null);
  }

  Future<void> _start(Future<void>? cleanup) {
    _timer?.cancel();
    return _pending = _issue(cleanup).whenComplete(() => _pending = null);
  }

  Future<void> _issue(Future<void>? cleanup) async {
    final renewing = _expires != null;
    try {
      if (cleanup != null) await cleanup;
      _check();
      await _prepare().timeout(const Duration(seconds: 5));
      _check();
      final start = _now();
      final cookie = await client
          .nativeVisit(cancelToken: _cancel)
          .timeout(const Duration(seconds: 15));
      _check();
      final lifetime = Duration(seconds: cookie.expiresIn);
      final expiry = start.add(lifetime);
      await _serialize(() => _install(cookie, expiry))
          .timeout(const Duration(seconds: 15));
      _check();
      _expires = expiry;
      _renewAt = start.add(lifetime * 0.75);
      _timer = Timer(_renewAt!.difference(_now()), () {
        if (!_current) {
          close().ignore();
          return;
        }
        // Timers can wake early after a system clock adjustment. Renew once
        // per elapsed interval rather than relying on a wall-clock comparison.
        _start(null).ignore();
      });
    } catch (error) {
      final notify = renewing && _current;
      final cleanup = close();
      if (notify) onFailure(error);
      await cleanup;
      rethrow;
    }
  }

  Future<void> _install(NativeVisitCookie cookie, DateTime expiry) async {
    await _verifyProfile();
    _check();
    _attemptedWrite = true;
    final written = await _cookies.setCookie(
      url: _url,
      name: NativeVisitCookie.name,
      value: cookie.value,
      path: '/',
      // Omitting Domain gives both Chromium implementations a host-only cookie.
      isHttpOnly: true,
      isSecure: cookie.secure,
      sameSite: HTTPCookieSameSitePolicy.STRICT,
      expiresDate: expiry.millisecondsSinceEpoch,
    );
    _check();
    if (!written) throw StateError('WebView rejected the login');
    await _verifyProfile();
    _check();
    final cookies = await _cookies.getCookies(url: _url);
    _check();
    final saved =
        cookies.where((c) => c.name == NativeVisitCookie.name).singleOrNull;
    // The pinned WebView2 plugin exposes CDP expiration in seconds, Android
    // returns milliseconds. Older Android engines omit security metadata.
    final rawExpiry = saved?.expiresDate;
    final millis = rawExpiry == null ? null : rawExpiry * (_windows ? 1000 : 1);
    if (saved == null ||
        saved.value != cookie.value ||
        saved.path != '/' ||
        (saved.domain != _url.host && (_windows || saved.domain != null)) ||
        saved.isHttpOnly != true ||
        saved.isSecure != cookie.secure ||
        saved.sameSite != HTTPCookieSameSitePolicy.STRICT ||
        saved.isSessionOnly == true ||
        millis == null ||
        (millis - expiry.millisecondsSinceEpoch).abs() > 1000 ||
        !expiry.isAfter(_now())) {
      throw StateError('WebView did not confirm the isolated login');
    }
  }

  /// Invalidate synchronously. An old close must never clear a subsequent
  /// login. Only touch this service's host, root path and named cookie.
  Future<void> close() {
    if (_closing != null) return _closing!;
    _closed = true;
    _timer?.cancel();
    _cancel.cancel();
    if (identical(_owners[_scope], this)) _owners.remove(_scope);
    return _closing = _attemptedWrite
        ? _serialize(_clear).timeout(const Duration(seconds: 15))
        : Future.value();
  }

  Future<void> _clear() async {
    await _verifyProfile();
    final removed = await _cookies.deleteCookie(
      url: _url,
      name: NativeVisitCookie.name,
      path: '/',
      domain: _windows ? _url.host : null,
    );
    await _verifyProfile();
    if (!removed ||
        (await _cookies.getCookies(url: _url)).any(
          (c) =>
              c.name == NativeVisitCookie.name &&
              (c.domain == null || c.domain == _url.host) &&
              (c.path == null || c.path == '/'),
        )) {
      throw StateError('WebView did not confirm login removal');
    }
  }
}
