import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'dart:isolate';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;

import 'src/pdf_mineru_result.dart';
import 'pdf_ocr_geometry.dart';

export 'src/pdf_mineru_result.dart' show decodeMineruResult, isMineruZip;

/// V4 accepts a base URL (including an optional /api/v4 prefix). A self-hosted
/// installation can also expose /file_parse, /v1/file_parse or /v1/tasks.
class MineruClient {
  MineruClient({
    String url = 'https://mineru.net',
    required String token,
    this.pollInterval = const Duration(seconds: 2),
    this.clientFactory = http.Client.new,
  })  : _url = url.trim().replaceFirst(RegExp(r'/+$'), ''),
        _token = token.trim();

  final String _url, _token;
  final Duration pollInterval;
  final http.Client Function() clientFactory;
  final _active = <http.Client>{};
  bool _disposed = false;

  static bool validConfig(
      {required String url, required String token, bool requireToken = true}) {
    final uri = _webUri(url.trim());
    return uri != null &&
        !uri.hasQuery &&
        (!requireToken ||
            uri.host != 'mineru.net' ||
            token.trim().isNotEmpty) &&
        !RegExp(r'[^!-~]').hasMatch(token.trim());
  }

  static Uri? _webUri(String url) {
    if (url.length > 8192 || RegExp(r'[\s\\]').hasMatch(url)) return null;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.port < 1 ||
        uri.port > 65535) {
      return null;
    }
    if (uri.scheme == 'https') return uri;
    if (uri.scheme == 'http' &&
        (uri.host == 'localhost' ||
            InternetAddress.tryParse(uri.host)?.isLoopback == true)) {
      return uri;
    }
    return null;
  }

  /// Exercise the configured endpoint, authentication, upload and result
  /// decoding with a fixed, generated sample. No document is involved.
  Future<bool> testConnection() async {
    final image = img.Image(width: 420, height: 128)
      ..clear(img.ColorUint8.rgb(255, 255, 255));
    img.drawString(image, 'OCR 12345',
        font: img.arial48, x: 52, y: 38, color: img.ColorUint8.rgb(0, 0, 0));
    final lines = await recognize(img.encodePng(image));
    final text =
        lines.map((line) => line.text).join().replaceAll(RegExp(r'\s+'), '');
    return text.contains('12345');
  }

  Future<List<OcrLine>> recognize(Uint8List png) async {
    if (_disposed || png.isEmpty || !validConfig(url: _url, token: _token)) {
      throw StateError('MinerU is unavailable');
    }
    final client = clientFactory();
    _active.add(client);
    try {
      final result =
          await _recognize(client, png).timeout(const Duration(minutes: 4));
      return await _decodeResult(result);
    } catch (_) {
      // Service messages, signed URLs and malformed JSON can contain secrets
      // or page text. Only report failure of the current page to the batch.
      throw const FormatException('MinerU recognition failed');
    } finally {
      if (_active.remove(client)) client.close();
    }
  }

  void dispose() {
    _disposed = true;
    for (final client in _active) {
      client.close();
    }
    _active.clear();
  }

  Future<Uint8List> _recognize(http.Client client, Uint8List png) async {
    final endpoint = Uri.parse(_url);
    if (endpoint.path.endsWith('/file_parse')) {
      return _multipart(client, endpoint, png);
    }
    if (endpoint.path.endsWith('/v1/tasks')) {
      return _tasks(client, endpoint, png);
    }
    final base = _url.endsWith('/api/v4') ? _url : '$_url/api/v4';
    final batch = await _api(client, Uri.parse('$base/file-urls/batch'), {
      'files': [
        {'name': 'page.png', 'is_ocr': true},
      ],
      // The pipeline model preserves per-line geometry for selection.
      'model_version': 'pipeline',
    });
    final id = _id(batch['batch_id']);
    final upload = _signed((batch['file_urls'] as List).single);
    // Signed object storage requests must not carry a Bearer or Content-Type.
    await _send(client, http.Request('PUT', upload)..bodyBytes = png);
    while (true) {
      final status =
          await _api(client, Uri.parse('$base/extract-results/batch/$id'));
      final result = (status['extract_result'] as List).single as Map;
      if (result['state'] == 'done') {
        return _download(client, _signed(result['full_zip_url']));
      }
      await _wait(result['state']);
    }
  }

  Future<Uint8List> _multipart(
      http.Client client, Uri endpoint, Uint8List png) async {
    final v1 = endpoint.path.endsWith('/v1/file_parse');
    final request = http.MultipartRequest('POST', endpoint)
      ..fields.addAll(v1
          ? {'ocr_mode': 'ocr', 'wait_timeout': '10'}
          : {
              'backend': 'pipeline',
              'parse_method': 'ocr',
              'return_middle_json': 'true',
              'return_md': 'false',
              'return_images': 'false',
            })
      ..files.add(http.MultipartFile.fromBytes(v1 ? 'file' : 'files', png,
          filename: 'page.png'));
    final bytes = await _send(client, request,
        authenticate: true,
        limit: _maxResult,
        timeout: const Duration(minutes: 3));
    if (!v1 || isMineruZip(bytes)) return bytes;
    var status = jsonDecode(utf8.decode(bytes)) as Map;
    final id = _id(status['request_id']);
    while (status['status'] != 'completed') {
      await _wait(status['status']);
      status = await _api(client, Uri.parse('$_url/$id'));
    }
    return _download(client, Uri.parse('$_url/$id/result'), authenticate: true);
  }

  Future<Uint8List> _tasks(
      http.Client client, Uri endpoint, Uint8List png) async {
    var status = await _api(client, endpoint, {
      'ocr_mode': 'ocr',
      'files': [
        {'file_name': 'page.png', 'bytes': png.length},
      ],
    });
    final id = _id(status['task_id']);
    final fileId = (status['files'] as List).single['file_id'] as String;
    var uploaded = false;
    while (true) {
      final file = (status['files'] as List).single as Map;
      if (file['file_id'] != fileId) throw const FormatException();
      if (file['status'] == 'completed') {
        final uri = _signed(file['result_url']);
        return _download(client, uri,
            authenticate: endpoint.origin == uri.origin);
      }
      final upload = file['upload'];
      if (!uploaded && file['status'] == 'waiting-file' && upload is Map) {
        final uri = _signed(upload['url']);
        final request = http.Request('PUT', uri)..bodyBytes = png;
        final headers = upload['headers'];
        if (headers is Map) {
          for (final name in headers.keys.cast<String>()) {
            if (name.toLowerCase() == 'content-type' ||
                name.toLowerCase().startsWith('x-')) {
              request.headers[name] = headers[name] as String;
            }
          }
        }
        await _send(client, request,
            authenticate: endpoint.origin == uri.origin);
        uploaded = true;
      } else {
        await _wait(file['status']);
      }
      status = await _api(client, Uri.parse('$_url/$id'));
    }
  }

  Future<void> _wait(Object? state) async {
    const pending = {
      'waiting-file',
      'pending',
      'running',
      'converting',
      'prepared',
      'submitting'
    };
    if (!pending.contains(state)) throw const FormatException();
    await Future<void>.delayed(pollInterval);
  }

  String _id(Object? value) {
    if (value is String && RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(value)) {
      return value;
    }
    throw const FormatException();
  }

  Uri _signed(Object? raw) {
    final uri = raw is String ? _webUri(raw) : null;
    if (uri == null ||
        (uri.scheme != 'https' && uri.origin != Uri.parse(_url).origin)) {
      throw const FormatException();
    }
    return uri;
  }

  Future<Map> _api(http.Client client, Uri uri, [Map? payload]) async {
    final request = http.Request(payload == null ? 'GET' : 'POST', uri);
    if (payload != null) {
      request.headers['content-type'] = 'application/json';
      request.bodyBytes = utf8.encode(jsonEncode(payload));
    }
    final bytes = await _send(client, request, authenticate: true);
    final json = jsonDecode(utf8.decode(bytes)) as Map;
    if (json.containsKey('code')) {
      if (json['code'] != 0) throw const FormatException();
      return json['data'] as Map;
    }
    return json;
  }

  static const _maxResult = 32 * 1024 * 1024;

  Future<Uint8List> _download(http.Client client, Uri uri,
          {bool authenticate = false}) =>
      _send(client, http.Request('GET', uri),
          authenticate: authenticate, limit: _maxResult);

  Future<Uint8List> _send(http.Client client, http.BaseRequest request,
      {bool authenticate = false,
      int limit = 256 * 1024,
      Duration timeout = const Duration(seconds: 45)}) async {
    if (!_active.contains(client)) throw const FormatException();
    request.followRedirects = false;
    if (authenticate && _token.isNotEmpty) {
      if (request.url.origin != Uri.parse(_url).origin) {
        throw const FormatException();
      }
      request.headers['authorization'] = 'Bearer $_token';
    }
    final response = await client.send(request).timeout(timeout);
    if (response.statusCode < 200 ||
        response.statusCode >= 300 ||
        (response.contentLength ?? 0) > limit) {
      await response.stream.listen(null).cancel();
      throw const FormatException();
    }
    final buffer = BytesBuilder(copy: false);
    await for (final chunk
        in response.stream.timeout(const Duration(seconds: 30))) {
      if (buffer.length + chunk.length > limit) throw const FormatException();
      buffer.add(chunk);
    }
    return buffer.takeBytes();
  }
}

Future<List<OcrLine>> _decodeResult(Uint8List bytes) =>
    Isolate.run(() => decodeMineruResult(bytes));
