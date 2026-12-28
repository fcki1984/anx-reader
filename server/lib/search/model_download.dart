import 'dart:async';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

/// Only model metadata supplies these URLs. Never forward cookies, user
/// credentials, or library data. Resolve a fresh CDN link on every resume.
class ModelDownload {
  ModelDownload(this.client);
  final http.Client client;
  bool cancelled = false;
  void cancel() {
    cancelled = true;
    client.close();
  }

  static bool _official(Uri url) =>
      url.scheme == 'https' &&
      url.userInfo.isEmpty &&
      url.port == 443 &&
      (url.host == 'huggingface.co' ||
          url.host.endsWith('.huggingface.co') ||
          url.host.endsWith('.hf.co'));

  Future<http.StreamedResponse> _resolve(Uri url, int offset) async {
    for (var i = 0; i < 6 && !cancelled && _official(url); i++) {
      final request = http.Request('GET', url)..followRedirects = false;
      request.headers['accept-encoding'] = 'identity';
      if (offset != 0) request.headers['range'] = 'bytes=$offset-';
      final response =
          await client.send(request).timeout(const Duration(seconds: 25));
      if (response.statusCode == 200 || response.statusCode == 206)
        return response;
      await response.stream.listen(null).cancel();
      if (!{301, 302, 303, 307, 308}.contains(response.statusCode)) break;
      final location = response.headers['location'];
      if (location == null) break;
      url = url.resolve(location);
    }
    throw const HttpException('Model unavailable');
  }

  Future<void> fetch(Directory dir, String name, Uri url, int size,
      Future<bool> Function(String) verify) async {
    final file = File(p.join(dir.path, name));
    var offset = file.existsSync() ? file.lengthSync() : 0;
    if (offset >= size) {
      if (offset == size && await verify(file.path)) return;
      await file.delete();
      offset = 0;
    }
    final res = await _resolve(url, offset);
    if (res.statusCode == 206 &&
        res.headers['content-range'] != 'bytes $offset-${size - 1}/$size') {
      throw const FormatException('Wrong range');
    }
    if (res.statusCode == 200) offset = 0;
    if (res.contentLength != null && res.contentLength != size - offset) {
      throw const FormatException('Wrong download length');
    }
    RandomAccessFile? sink;
    try {
      await for (final block
          in res.stream.timeout(const Duration(seconds: 30))) {
        if (cancelled) throw const HttpException('Cancelled');
        if (block.isEmpty) continue;
        if (offset + block.length > size)
          throw const FormatException('Too large');
        sink ??= await file.open(
            mode: offset == 0 ? FileMode.write : FileMode.append);
        await sink.writeFrom(block);
        offset += block.length;
      }
    } finally {
      await sink?.close();
    }
    if (offset != size) throw const HttpException('Interrupted');
    if (!await verify(file.path)) {
      await file.delete();
      throw const FormatException('Wrong model digest');
    }
  }
}
