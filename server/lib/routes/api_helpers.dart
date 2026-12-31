import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';

import '../auth/auth_service.dart';
import '../db/cloud_database.dart' show CloudBookRow;

const String principalContextKey = 'anx.principal';

/// Check the file the reader actually opened inside the write transaction.
/// Older clients omit the field. A supplied null or empty value cannot
/// identify an edition, even if the cloud book itself has lost its original.
bool matchesReadingEdition(CloudBookRow? book, Map<String, dynamic> body) =>
    !body.containsKey('fileSha256') ||
    (book != null &&
        !book.record.isDeleted &&
        book.fileSha256?.isNotEmpty == true &&
        body['fileSha256'] == book.fileSha256);

AuthPrincipal requirePrincipal(Request req) {
  final p = req.context[principalContextKey];
  if (p is! AuthPrincipal) {
    throw StateError('Missing authenticated principal');
  }
  return p;
}

/// The single-owner administration surface is bound to the current
/// Web visit, including when a different browser tab has changed the cookie.
bool isWebAdmin(Request req) {
  final who = requirePrincipal(req);
  return who.webLogin && req.headers['x-anx-device'] == who.deviceId;
}

String decodePathParam(String raw) {
  try {
    return Uri.decodeComponent(raw);
  } catch (_) {
    return raw;
  }
}

bool isHttpsRequest(Request req) {
  final proto = req.headers['x-forwarded-proto']?.toLowerCase();
  if (proto == 'https') return true;
  return req.requestedUri.scheme == 'https';
}

// Trust only an exact, explicitly configured TCP peer. Nginx overwrites
// X-Real-IP with the connection address and does not append user values.
String resolveClientIp(Request req, {String? trustedProxy}) {
  final info = req.context['shelf.io.connection_info'];
  if (info is! HttpConnectionInfo) return 'unknown';
  final peer = info.remoteAddress;
  if (trustedProxy != null && peer == InternetAddress.tryParse(trustedProxy)) {
    final realIp = InternetAddress.tryParse(req.headers['x-real-ip'] ?? '');
    if (realIp != null) return realIp.address;
  }
  return peer.address;
}

Response jsonOk(Object? body,
    {int status = 200, Map<String, Object>? headers}) {
  return Response(
    status,
    body: jsonEncode(body),
    headers: {
      'content-type': 'application/json; charset=utf-8',
      'cache-control': 'private, no-store',
      ...?headers,
    },
  );
}

Response jsonError(
  int status,
  String code,
  String message, {
  Map<String, Object>? headers,
}) {
  return Response(
    status,
    body: jsonEncode({'error': code, 'message': message}),
    context: {'anx.errorCode': code},
    headers: {
      'content-type': 'application/json; charset=utf-8',
      'cache-control': 'private, no-store',
      ...?headers,
    },
  );
}

Future<String> _readBoundedBody(Request req, int limit) async {
  final bytes = BytesBuilder(copy: false);
  var length = 0;
  await for (final chunk in req.read()) {
    length += chunk.length;
    // Cancelling an unfinished HttpRequest can close the socket before
    // Shelf replies. Discard a short excess without retaining or decoding it.
    if (length > limit + (64 << 10))
      throw const FormatException('Body too large');
    if (length <= limit) bytes.add(chunk);
  }
  if (length > limit) throw const FormatException('Body too large');
  return utf8.decode(bytes.takeBytes());
}

Future<Map<String, dynamic>> readJsonBody(Request req, {int? maxBytes}) async {
  final raw = maxBytes == null
      ? await req.readAsString()
      : await _readBoundedBody(req, maxBytes);
  if (raw.trim().isEmpty) return <String, dynamic>{};
  final decoded = jsonDecode(raw);
  if (decoded is! Map) {
    throw const FormatException('Expected JSON object body');
  }
  return decoded.map((k, v) => MapEntry(k.toString(), v));
}

// Only opt in authenticated web file reads. The browser has to ask the
// server again before displaying a local copy. Never cache sync blobs,
// partially downloaded originals, errors, or a request without a library.
const privateFileCache = 'private, no-cache, must-revalidate, no-transform';

String browserFileCache(Request req) =>
    req.method == 'GET' &&
            !req.headers.containsKey('range') &&
            req.url.queryParameters.containsKey('libraryId') &&
            req.url.queryParameters.containsKey('generation') &&
            requirePrincipal(req).viaCookie
        ? privateFileCache
        : 'private, no-store';

/// Serves a local file with HTTP Range (`206 Partial Content`) and ETag (`304`).
Future<Response> serveFileWithRange(
  Request req,
  File file, {
  required String mimeType,
  required String etag,
  String? contentDisposition,
  String cacheControl = 'private, no-store',
}) async {
  if (!await file.exists()) {
    return jsonError(404, 'not_found', 'File not found');
  }
  final quotedEtag = '"$etag"';
  final ifNoneMatch = req.headers['if-none-match']?.trim();
  if (ifNoneMatch == quotedEtag || ifNoneMatch == etag) {
    return Response.notModified(
      headers: {
        'etag': quotedEtag,
        'cache-control': cacheControl,
      },
    );
  }

  final totalLength = await file.length();
  final baseHeaders = <String, Object>{
    'content-type': mimeType,
    'accept-ranges': 'bytes',
    'etag': quotedEtag,
    'cache-control': cacheControl,
    'x-content-type-options': 'nosniff',
    if (contentDisposition != null) 'content-disposition': contentDisposition,
  };

  if (req.method == 'HEAD') {
    return Response.ok(
      null,
      headers: {...baseHeaders, 'content-length': '$totalLength'},
    );
  }

  final rangeHeader = req.headers['range'];
  if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
    final spec = rangeHeader.substring('bytes='.length).split(',').first.trim();
    final dash = spec.indexOf('-');
    if (dash >= 0) {
      final startStr = spec.substring(0, dash).trim();
      final endStr = spec.substring(dash + 1).trim();
      int start;
      int end;
      if (startStr.isEmpty) {
        final suffix = int.tryParse(endStr);
        if (suffix == null || suffix <= 0) {
          return Response(416,
              headers: {'content-range': 'bytes */$totalLength'});
        }
        start = (totalLength - suffix).clamp(0, totalLength);
        end = totalLength - 1;
      } else {
        final parsedStart = int.tryParse(startStr);
        final parsedEnd =
            endStr.isEmpty ? totalLength - 1 : int.tryParse(endStr);
        if (parsedStart == null ||
            parsedEnd == null ||
            parsedStart < 0 ||
            parsedStart >= totalLength ||
            parsedEnd < parsedStart) {
          return Response(416,
              headers: {'content-range': 'bytes */$totalLength'});
        }
        start = parsedStart;
        end = parsedEnd >= totalLength ? totalLength - 1 : parsedEnd;
      }

      final length = end - start + 1;
      return Response(
        206,
        body: file.openRead(start, end + 1),
        headers: {
          ...baseHeaders,
          'content-range': 'bytes $start-$end/$totalLength',
          'content-length': '$length',
        },
      );
    }
  }

  return Response.ok(
    file.openRead(),
    headers: {...baseHeaders, 'content-length': '$totalLength'},
  );
}

const retiredReadingKinds = {'book_methods', 'book_memories', 'topics'};
