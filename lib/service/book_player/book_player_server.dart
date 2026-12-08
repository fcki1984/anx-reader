import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as io;

class RegisteredBookHandle {
  const RegisteredBookHandle({
    required this.handle,
    required this.url,
  });

  final String handle;
  final String url;
}

class Server {
  static final Server _singleton = Server._internal();

  factory Server() {
    return _singleton;
  }

  Server._internal() : _sessionToken = _generateRandomHex(16);

  HttpServer? _server;

  /// Process-lifetime random token preserved across iOS resume `start()` calls
  /// so already-open reader WebViews remain authorized while unauthenticated
  /// local callers cannot read books, fonts, or background images.
  final String _sessionToken;

  /// Explicitly authorized book files keyed by random handle ID.
  /// Supports multiple concurrent sessions (active reader + headless search +
  /// metadata import) without ever allowing arbitrary filesystem paths.
  final Map<String, String> _registeredBooks = {};

  String get sessionToken => _sessionToken;

  Future<void> start({int? portOverride}) async {
    if (_server != null) {
      AnxLog.info(
        'Server: Existing instance detected on port ${_server?.port}, restarting',
      );
      await stop();
    }

    var handler = const shelf.Pipeline()
        .addMiddleware(shelf.logRequests())
        .addHandler(_handleRequests);

    final int requestedPort = portOverride ?? Prefs().lastServerPort;

    try {
      _server = await io.serve(handler, '127.0.0.1', requestedPort);
    } catch (e, s) {
      AnxLog.warning(
          'Server: Failed to bind to port $requestedPort, trying random port $e',
          s);
      _server = await io.serve(handler, '127.0.0.1', 0);
    }

    if (portOverride == null) {
      Prefs().lastServerPort = _server!.port;
    }
    AnxLog.info(
        'Server: Serving at http://${_server?.address.host}:${_server?.port}');
  }

  int get port {
    return _server?.port ?? Prefs().lastServerPort;
  }

  Future<void> stop() async {
    if (_server == null) {
      return;
    }
    final stoppedPort = _server!.port;
    await _server?.close(force: true);
    _server = null;
    AnxLog.info('Server: Server stopped (port $stoppedPort)');
  }

  /// Registers a single local book file for serving under a random handle.
  /// Preserves the file's original basename/extension in the URL pathname so
  /// foliate-js format detection (`.epub`, `.cbz`, `.fb2`, `.fb2.zip`, etc.)
  /// continues to work accurately.
  RegisteredBookHandle registerBookFile(String filePath) {
    final handle = _generateRandomHex(12);
    _registeredBooks[handle] = filePath;
    final safeName = _sanitizeUrlFileName(path.basename(filePath));
    final url =
        'http://127.0.0.1:$port/book/$_sessionToken/$handle/${Uri.encodeComponent(safeName)}';
    return RegisteredBookHandle(handle: handle, url: url);
  }

  void unregisterBookHandle(String? handle) {
    if (handle == null || handle.isEmpty) return;
    _registeredBooks.remove(handle);
  }

  /// Builds a token-scoped font URL whose trailing segment is the URL-encoded
  /// font filename so Chinese characters, spaces, `#`, `?`, or parentheses work
  /// reliably in CSS `@font-face` while ASCII filenames remain unchanged.
  String fontUrl(String fileName) {
    final safeBase = path.basename(fileName);
    return 'http://127.0.0.1:$port/fonts/$_sessionToken/${Uri.encodeComponent(safeBase)}';
  }

  String bgimgAssetUrl(String assetPath) {
    final normalized = assetPath.replaceAll('\\', '/').replaceFirst(
          RegExp(r'^/+'),
          '',
        );
    return 'http://127.0.0.1:$port/bgimg/$_sessionToken/assets/$normalized';
  }

  String bgimgLocalUrl(String fileName) {
    final safeBase = path.basename(fileName);
    return 'http://127.0.0.1:$port/bgimg/$_sessionToken/local/${Uri.encodeComponent(safeBase)}';
  }

  Future<String> _loadAsset(String assetPath) async {
    return await rootBundle.loadString(assetPath);
  }

  String get _allowedOrigin => 'http://127.0.0.1:$port';

  Map<String, String> _responseHeaders(
    shelf.Request request,
    Map<String, String> base, {
    bool allowOpaqueNullOrigin = false,
  }) {
    final headers = Map<String, String>.from(base);
    final origin = request.headers['origin'];
    if (origin != null && origin == _allowedOrigin) {
      headers['Access-Control-Allow-Origin'] = _allowedOrigin;
      headers['Vary'] = 'Origin';
    } else if (allowOpaqueNullOrigin && origin == 'null') {
      // Sandboxed / blob EPUB chapter iframes send `Origin: null` for CSS
      // `@font-face` CORS fetches. Token-authenticated routes safely allow
      // anonymous CORS without ever exposing resources to external web origins.
      headers['Access-Control-Allow-Origin'] = '*';
      headers['Vary'] = 'Origin';
    }
    return headers;
  }

  bool _isAllowedOrigin(
    shelf.Request request, {
    bool allowOpaqueNullOrigin = false,
  }) {
    final origin = request.headers['origin'];
    if (origin == null || origin.isEmpty) {
      return true;
    }
    if (origin == _allowedOrigin) {
      return true;
    }
    if (allowOpaqueNullOrigin && origin == 'null') {
      return true;
    }
    return false;
  }

  shelf.Response _preflightResponse(
    shelf.Request request, {
    required bool allowOpaqueNullOrigin,
  }) {
    return shelf.Response(
      204,
      headers: _responseHeaders(
        request,
        const {
          'Access-Control-Allow-Methods': 'GET, OPTIONS',
          'Access-Control-Allow-Headers': '*',
          'Access-Control-Max-Age': '86400',
        },
        allowOpaqueNullOrigin: allowOpaqueNullOrigin,
      ),
    );
  }

  bool _tokenMatches(String candidate) {
    if (candidate.length != _sessionToken.length) return false;
    var diff = 0;
    for (var i = 0; i < candidate.length; i++) {
      diff |= candidate.codeUnitAt(i) ^ _sessionToken.codeUnitAt(i);
    }
    return diff == 0;
  }

  Future<shelf.Response> _handleRequests(shelf.Request request) async {
    final uriPath = request.requestedUri.path;
    final isTokenScopedRoute = uriPath.startsWith('/book/') ||
        uriPath.startsWith('/fonts/') ||
        uriPath.startsWith('/bgimg/');

    if (!_isAllowedOrigin(
      request,
      allowOpaqueNullOrigin: isTokenScopedRoute,
    )) {
      return shelf.Response.forbidden('Cross-origin access denied');
    }

    if (request.method.toUpperCase() == 'OPTIONS') {
      return _preflightResponse(
        request,
        allowOpaqueNullOrigin: isTokenScopedRoute,
      );
    }

    AnxLog.info('Server: Request for $uriPath');

    if (uriPath.startsWith('/book/')) {
      return _handleBookRequest(request);
    } else if (uriPath.startsWith('/fonts/')) {
      return _handleFontRequest(request);
    } else if (uriPath.startsWith('/foliate-js/')) {
      return _handleFoliateAssetRequest(request, uriPath);
    } else if (uriPath.startsWith('/bgimg/')) {
      return await _handleBgimgRequest(request);
    } else {
      return shelf.Response.notFound('Not found');
    }
  }

  shelf.Response _handleBookRequest(shelf.Request request) {
    // Expected path segments: ['book', '<token>', '<handle>', '<filename>']
    final segments = request.requestedUri.pathSegments;
    if (segments.length != 4 || segments[0] != 'book') {
      return shelf.Response.forbidden('Invalid book request');
    }
    final token = segments[1];
    final handle = segments[2];
    if (!_tokenMatches(token)) {
      return shelf.Response.forbidden('Invalid session token');
    }
    final registeredPath = _registeredBooks[handle];
    if (registeredPath == null) {
      return shelf.Response.notFound('Book handle not registered');
    }
    final file = File(registeredPath);
    if (!file.existsSync()) {
      return shelf.Response.notFound('Book not found');
    }
    return shelf.Response.ok(
      file.openRead(),
      headers: _responseHeaders(
        request,
        {
          'Content-Type': 'application/epub+zip',
        },
        allowOpaqueNullOrigin: true,
      ),
    );
  }

  String _fontContentType(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.ttf')) return 'font/ttf';
    if (lower.endsWith('.otf')) return 'font/otf';
    if (lower.endsWith('.woff2')) return 'font/woff2';
    if (lower.endsWith('.woff')) return 'font/woff';
    if (lower.endsWith('.ttc') || lower.endsWith('.otc')) {
      return 'font/collection';
    }
    return 'application/octet-stream';
  }

  shelf.Response _handleFontRequest(shelf.Request request) {
    // Expected path segments: ['fonts', '<token>', '<fileName>']
    // Note: Uri.pathSegments already percent-decodes each segment once.
    final segments = request.requestedUri.pathSegments;
    if (segments.length != 3 || segments[0] != 'fonts') {
      return shelf.Response.forbidden('Invalid font request');
    }
    if (!_tokenMatches(segments[1])) {
      return shelf.Response.forbidden('Invalid session token');
    }
    final rawName = segments[2];
    if (rawName.isEmpty ||
        rawName == '.' ||
        rawName == '..' ||
        rawName.contains('/') ||
        rawName.contains('\\') ||
        rawName.contains('..')) {
      return shelf.Response.forbidden('Invalid font filename');
    }

    final fontDir = getFontDir();
    final canonicalDir = path.canonicalize(fontDir.path);
    final candidatePath = path.canonicalize(path.join(canonicalDir, rawName));
    if (!path.isWithin(canonicalDir, candidatePath)) {
      return shelf.Response.forbidden('Font path out of bounds');
    }
    final file = File(candidatePath);
    if (!file.existsSync()) {
      return shelf.Response.notFound('Font not found');
    }
    return shelf.Response.ok(
      file.openRead(),
      headers: _responseHeaders(
        request,
        {
          'Content-Type': _fontContentType(rawName),
          'cache-control': 'public, max-age=31536000',
        },
        allowOpaqueNullOrigin: true,
      ),
    );
  }

  Future<shelf.Response> _handleFoliateAssetRequest(
    shelf.Request request,
    String uriPath,
  ) async {
    final relative = Uri.decodeComponent(uriPath.substring('/foliate-js/'.length));
    if (relative.isEmpty ||
        relative.startsWith('/') ||
        relative.contains('\\') ||
        relative.split('/').any((seg) => seg == '..')) {
      return shelf.Response.forbidden('Invalid asset path');
    }
    final assetKey = 'assets/foliate-js/$relative';
    try {
      if (uriPath.endsWith('.epub')) {
        final file = await rootBundle.load(assetKey);
        return shelf.Response.ok(
          file.buffer.asUint8List(),
          headers: _responseHeaders(request, {
            'Content-Type': 'application/epub+zip',
          }),
        );
      }
      final content = await _loadAsset(assetKey);

      String contentType;
      if (uriPath.endsWith('.html')) {
        contentType = 'text/html';
      } else if (uriPath.endsWith('.css')) {
        contentType = 'text/css';
      } else if (uriPath.endsWith('.js')) {
        contentType = 'application/javascript';
      } else if (uriPath.endsWith('.json')) {
        contentType = 'application/json';
      } else {
        contentType = 'application/octet-stream';
      }

      return shelf.Response.ok(
        content,
        headers: _responseHeaders(request, {
          'Content-Type': contentType,
        }),
      );
    } catch (_) {
      return shelf.Response.notFound('Asset not found');
    }
  }

  Future<shelf.Response> _handleBgimgRequest(shelf.Request request) async {
    // Expected: /bgimg/<token>/assets/<assetPath...> or /bgimg/<token>/local/<fileName>
    final segments = request.requestedUri.pathSegments;
    if (segments.length < 4 || segments[0] != 'bgimg') {
      return shelf.Response.forbidden('Invalid bgimg request');
    }
    if (!_tokenMatches(segments[1])) {
      return shelf.Response.forbidden('Invalid session token');
    }
    final kind = segments[2];
    ByteBuffer? fileBuffer;

    if (kind == 'assets') {
      final assetRel = segments.sublist(3).join('/');
      if (assetRel.isEmpty ||
          assetRel.contains('\\') ||
          assetRel.split('/').any((seg) => seg == '..') ||
          !assetRel.startsWith('assets/images/bgimg/')) {
        return shelf.Response.forbidden('Background asset out of bounds');
      }
      try {
        fileBuffer = (await rootBundle.load(assetRel)).buffer;
      } catch (_) {
        return shelf.Response.notFound('Bgimg asset not found');
      }
    } else if (kind == 'local') {
      if (segments.length != 4) {
        return shelf.Response.forbidden('Invalid local bgimg path');
      }
      final rawName = segments[3];
      if (rawName.isEmpty ||
          rawName == '.' ||
          rawName == '..' ||
          rawName.contains('/') ||
          rawName.contains('\\') ||
          rawName.contains('..')) {
        return shelf.Response.forbidden('Invalid local bgimg filename');
      }
      final bgimgDir = getBgimgDir();
      final canonicalDir = path.canonicalize(bgimgDir.path);
      final candidatePath = path.canonicalize(path.join(canonicalDir, rawName));
      if (!path.isWithin(canonicalDir, candidatePath)) {
        return shelf.Response.forbidden('Bgimg path out of bounds');
      }
      final localFile = File(candidatePath);
      if (!localFile.existsSync()) {
        return shelf.Response.notFound('Bgimg not found');
      }
      fileBuffer = (await localFile.readAsBytes()).buffer;
    } else {
      return shelf.Response.notFound('Bgimg not found');
    }

    return shelf.Response.ok(
      fileBuffer.asUint8List(),
      headers: _responseHeaders(
        request,
        {
          'Content-Type': 'image/png',
        },
        allowOpaqueNullOrigin: true,
      ),
    );
  }
}

String _generateRandomHex(int byteLength) {
  final random = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < byteLength; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

String _sanitizeUrlFileName(String rawName) {
  final cleaned = rawName
      .replaceAll(RegExp(r'[/\\]'), '_')
      .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '')
      .trim();
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
    return 'book.epub';
  }
  return cleaned;
}
