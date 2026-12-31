import 'dart:async';
import 'dart:convert';
import 'ai_failure.dart';
import 'package:http/http.dart' as http;
import 'model_transport.dart';

Uri? searchEndpoint(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !{'http', 'https'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.port < 1 ||
      uri.port > 65535) return null;
  return uri;
}

Future<List<Json>> webLookup(
    http.Client client, Map config, String term, Future<void> abort,
    {int count = 5, Duration timeout = const Duration(seconds: 15)}) async {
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

Future<List<Json>> _lookup(http.Client client, Map config, String term,
    Future<void> abort, int count) async {
  final endpoint = searchEndpoint(config['baseUrl']);
  final key = config['apiKey'] as String;
  if (endpoint == null ||
      term.trim().isEmpty ||
      term.length > 120 ||
      RegExp(r'[\x00-\x1f@]|https?://|\bBearer\s|\b(?:sk|tvly)-\w+-',
              caseSensitive: false)
          .hasMatch(term) ||
      key.isNotEmpty && term.contains(key)) throw AiFailure('search_query');
  final request = http.AbortableRequest('POST', endpoint, abortTrigger: abort)
    ..followRedirects = false
    ..headers.addAll({
      'content-type': 'application/json',
      if (key.isNotEmpty) 'authorization': 'Bearer $key'
    })
    ..body = jsonEncode({'query': term.trim(), 'max_results': count});
  final res = await client.send(request);
  if (res.statusCode != 200) {
    await res.stream.listen(null).cancel();
    throw AiFailure.httpStatus('search', res.statusCode);
  }
  final data = <int>[];
  await for (final chunk in res.stream) {
    if (data.length + chunk.length > 1024 * 1024)
      throw AiFailure('search_format');
    data.addAll(chunk);
  }
  final payload = jsonDecode(utf8.decode(data));
  if (payload is! Map ||
      payload['error'] != null ||
      payload['results'] is! List) {
    throw AiFailure('search_format');
  }
  final results = payload['results'] as List;
  final seen = <Uri>{}, hits = <Json>[];
  for (final result in results.whereType<Map>()) {
    final raw = result['url'];
    if (raw is! String || raw.length > 2048 || RegExp(r'[\s\\]').hasMatch(raw))
      continue;
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        !seen.add(uri)) continue;
    String clip(Object? value, int n) =>
        value is String ? String.fromCharCodes(value.trim().runes.take(n)) : '';
    final title = clip(result['title'], 180);
    final hit = {
      'url': uri.toString(),
      'title': title.isEmpty ? uri.host : title,
      'snippet': clip(result['content'], 600)
    };
    if (key.isNotEmpty && hit.values.any((v) => v.contains(key))) continue;
    hits.add(hit);
    if (hits.length == count) break;
  }
  if (results.isNotEmpty && hits.isEmpty) throw AiFailure('search_format');
  return hits;
}
