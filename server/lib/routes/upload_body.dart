import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';

import 'api_helpers.dart';

// Upload receipts, lengths and range offsets must round-trip exactly through
// JSON numbers in both the Web client and older browser sessions.
const maxUploadBytes = (1 << 53) - 1;

class UploadFailure implements Exception {
  const UploadFailure(this.status, this.code, this.message);
  final int status;
  final String code, message;
  Response response() => jsonError(status, code, message);
}

const uploadSizeUnrepresentable = UploadFailure(
    413,
    'upload_size_unrepresentable',
    'File size exceeds the exact integer range of the upload protocol.');
const _lengthExceeded = UploadFailure(413, 'upload_length_exceeded',
    'Upload exceeds the declared length for this request.');
const _badSize = UploadFailure(
    400, 'invalid_size', 'Incomplete file or incorrect upload length.');

String uploadName(String raw) {
  try {
    return Uri.decodeComponent(raw);
  } on ArgumentError {
    throw const UploadFailure(400, 'invalid_filename', 'Invalid file name.');
  } on FormatException {
    throw const UploadFailure(400, 'invalid_filename', 'Invalid file name.');
  }
}

int? uploadSize(String? value, int limit) {
  if (value == null) return null;
  if (!RegExp(r'^\d+$').hasMatch(value)) throw _badSize;
  final size = int.tryParse(value);
  if (size == null || size > maxUploadBytes) throw uploadSizeUnrepresentable;
  if (size > limit) throw _lengthExceeded;
  return size;
}

/// Count delivered bytes as well. A reverse proxy may drop Content-Length
/// and forward the request using chunked transfer encoding.
Stream<List<int>> uploadBody(Request request,
    {int limit = maxUploadBytes, bool multipart = false}) {
  final declared = uploadSize(request.headers['content-length'], limit);
  final expected =
      multipart ? null : uploadSize(request.headers['x-anx-file-size'], limit);
  if (expected != null && declared != null && expected != declared)
    throw _badSize;
  return checkedUpload(request.read(),
      limit: limit, expected: expected ?? declared);
}

Stream<List<int>> checkedUpload(Stream<List<int>> input,
    {required int limit, int? expected}) async* {
  var count = 0;
  await for (final chunk in input) {
    count += chunk.length;
    // Allow a normal overrun to finish so Shelf can reply 413. Never store
    // excess bytes or keep consuming a stream arbitrarily far over the limit.
    if (count > limit) {
      if (count > maxUploadBytes) throw uploadSizeUnrepresentable;
      if (count - limit > 1 << 20) throw _lengthExceeded;
      continue;
    }
    if (expected != null && count > expected) throw _badSize;
    // Bound each synchronous digest update even on large socket reads.
    const block = 256 << 10;
    for (var start = 0; start < chunk.length; start += block) {
      final end = (start + block).clamp(0, chunk.length);
      yield chunk.length <= block
          ? chunk
          : chunk is Uint8List
              ? Uint8List.sublistView(chunk, start, end)
              : chunk.sublist(start, end);
    }
  }
  if (count > limit) throw _lengthExceeded;
  if (expected != null && count != expected) throw _badSize;
  if (count == 0) throw const UploadFailure(400, 'invalid_book', 'Empty file.');
}

/// Stream the first file of a form through the same importer as a raw file.
/// The file stream only ends after the closing boundary and HTTP EOF. Waiting
/// on a nested MIME part alone can hang when the transport ends mid-part.
class BookForm {
  BookForm(Stream<List<int>> body, String boundary)
      : _body = StreamIterator(body),
        _delimiter = '\r\n--$boundary' {
    if (boundary.isEmpty ||
        boundary.length > 70 ||
        boundary.contains(RegExp(r'[\r\n]'))) throw _invalid;
  }
  static const _invalid =
      UploadFailure(400, 'invalid_multipart', 'Incomplete or invalid form.');
  final StreamIterator<List<int>> _body;
  final String _delimiter;
  String _pending = '\r\n';
  Future<void> cancel() => _body.cancel();

  // Latin-1 is a reversible one-byte mapping for searching ASCII delimiters.
  // Keep only the possible split delimiter between input chunks.
  Stream<String> _until(String marker) async* {
    while (true) {
      final at = _pending.indexOf(marker);
      if (at >= 0) {
        if (at > 0) yield _pending.substring(0, at);
        _pending = _pending.substring(at + marker.length);
        return;
      }
      final keep = _pending.length - marker.length + 1;
      if (keep > 0) {
        yield _pending.substring(0, keep);
        _pending = _pending.substring(keep);
      }
      if (!await _body.moveNext()) throw _invalid;
      _pending += latin1.decode(_body.current);
    }
  }

  Future<String?> _nextHeaders() async {
    while (_pending.length < 2) {
      if (!await _body.moveNext()) throw _invalid;
      _pending += latin1.decode(_body.current);
    }
    if (_pending.startsWith('--')) {
      _pending = _pending.substring(2);
      while (_pending.length < 2) {
        if (!await _body.moveNext()) {
          if (_pending.isNotEmpty) throw _invalid;
          return null;
        }
        _pending += latin1.decode(_body.current);
      }
      // Never silently accept a delimiter prefix inside the binary file.
      if (!_pending.startsWith('\r\n')) throw _invalid;
      while (await _body.moveNext()) {}
      return null;
    }
    if (!_pending.startsWith('\r\n')) throw _invalid;
    _pending = _pending.substring(2);
    final headers = StringBuffer();
    await for (final piece in _until('\r\n\r\n')) {
      if (headers.length + piece.length > 16384) throw _invalid;
      headers.write(piece);
    }
    return utf8.decode(latin1.encode(headers.toString()));
  }

  Future<String> firstFile() async {
    await _until(_delimiter).drain<void>();
    while (true) {
      final headers = await _nextHeaders();
      if (headers == null) throw _invalid;
      final disposition = RegExp(r'^content-disposition:([^\r\n]+)',
              caseSensitive: false, multiLine: true)
          .firstMatch(headers);
      if (disposition != null) {
        try {
          final params = HeaderValue.parse(disposition.group(1)!).parameters;
          final encoded = params['filename*'];
          if (encoded != null && encoded.toLowerCase().startsWith("utf-8''")) {
            return uploadName(encoded.substring(7));
          }
          final name = params['filename'];
          if (name != null && name.isNotEmpty) return name;
        } on HttpException {
          throw _invalid;
        }
      }
      await _until(_delimiter).drain<void>();
    }
  }

  Stream<List<int>> file() async* {
    await for (final piece in _until(_delimiter)) {
      yield latin1.encode(piece);
    }
    while (await _nextHeaders() != null) {
      await _until(_delimiter).drain<void>();
    }
  }
}
