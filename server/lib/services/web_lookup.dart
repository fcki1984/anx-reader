import 'dart:async';
import 'dart:convert';
import 'ai_failure.dart';
import 'package:http/http.dart' as http;
import 'model_transport.dart';
import 'search_endpoint.dart';
export 'search_endpoint.dart';

Future<List<Json>> webLookup(
    http.Client client, Map config, String term, Future<void> abort,
    {int? count, Duration timeout = const Duration(seconds: 15)}) async {
  final expired = Completer<void>();
  try {
    return await _lookup(
            client, config, term, Future.any([abort, expired.future]), count)
        .timeout(timeout, onTimeout: () {
      expired.complete();
      throw TimeoutException('Search timeout');
    });
  } on http.RequestAbortedException {
    rethrow;
  } catch (error) {
    throw AiFailure.upstream('search', error);
  }
}

// Match credential syntax and addresses, leaving ordinary mentions, public
// paths containing @, and whitespace in a multi-line search untouched.
final _privateData = RegExp(
  r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'
  r'|//[^\s/?#]*@'
  r'|[\w.%+-]@[\w-]+(?:\.[\w-]+)+'
  r'|\bBearer\s+[a-z0-9._~+/-]+=*'
  r'|\b(?:sk|tvly)-[\w-]{6,}'
  r'|\b(?:api[_-]?key|access[_-]?token|refresh[_-]?token|authorization|'
  r'client[_-]?secret|token|password|secret|signature|x-amz-signature|'
  r'x-goog-signature|credential|session[_-]?id|auth|sig|key)"?\s*[:=]\s*\S',
  caseSensitive: false,
);
final _escaped = RegExp(r'(?:%[0-9a-fA-F]{2})+');

bool _containsPrivateData(String value, String key) {
  bool blocked(String text) =>
      (key.isNotEmpty && text.contains(key)) || _privateData.hasMatch(text);
  if (blocked(value)) return true;
  if (!value.contains('%')) return false;
  // A literal percent in the surrounding prose must not prevent inspection
  // of encoded parameters or user information in a URL.
  final decoded = value.replaceAllMapped(_escaped, (match) {
    try {
      return Uri.decodeComponent(match[0]!);
    } on FormatException {
      return match[0]!;
    }
  });
  return blocked(decoded);
}

Future<List<Json>> _lookup(http.Client client, Map config, String term,
    Future<void> abort, int? count) async {
  final endpoint = searchEndpoint(config['baseUrl']);
  final key = config['apiKey'] as String;
  if (endpoint == null ||
      term.trim().isEmpty ||
      _containsPrivateData(term, key)) {
    throw AiFailure('search_query');
  }
  final request = http.AbortableRequest('POST', endpoint, abortTrigger: abort)
    ..followRedirects = false
    ..headers.addAll({
      'content-type': 'application/json',
      if (key.isNotEmpty) 'authorization': 'Bearer $key'
    })
    ..body = jsonEncode({'query': term.trim(), 'max_results': count ?? 5});
  final res = await client.send(request);
  if (res.statusCode != 200) {
    await res.stream.listen(null).cancel();
    throw AiFailure.httpStatus('search', res.statusCode);
  }
  final payload =
      await res.stream.transform(utf8.decoder).transform(json.decoder).single;
  if (payload is! Map ||
      payload['error'] != null ||
      payload['results'] is! List) {
    throw AiFailure('search_format');
  }
  final results = payload['results'] as List;
  final seen = <Uri>{}, hits = <Json>[];
  for (final result in results.whereType<Map>()) {
    final raw = result['url'];
    if (raw is! String ||
        RegExp(r'[\s\\]').hasMatch(raw) ||
        _containsPrivateData(raw, key)) continue;
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.port < 1 ||
        uri.port > 65535) continue;
    final title = result['title'];
    final content = result['content'];
    final hit = {
      'url': uri.toString(),
      'title':
          title is String && title.trim().isNotEmpty ? title.trim() : uri.host,
      'snippet': content is String ? content : ''
    };
    if (key.isNotEmpty && hit.values.any((v) => v.contains(key))) continue;
    if (!seen.add(uri)) continue;
    hits.add(hit);
    // Only the explicit probe/native request constrains local consumption.
    if (hits.length == count) break;
  }
  if (results.isNotEmpty && hits.isEmpty) throw AiFailure('search_format');
  return hits;
}
