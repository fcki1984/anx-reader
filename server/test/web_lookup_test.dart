import 'dart:async';
import 'dart:convert';

import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/web_lookup.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  const config = {
    'baseUrl': 'https://search.invalid/search',
    'apiKey': 'my-fixture-key',
  };

  test('public queries preserve mentions, URLs, line breaks and long text',
      () async {
    final sent = <String>[];
    final mock = MockClient((req) async {
      expect(req.url.toString(), config['baseUrl']);
      expect(req.followRedirects, false);
      expect(req.headers['authorization'], 'Bearer my-fixture-key');
      final body = jsonDecode(req.body);
      sent.add(body['query'] as String);
      expect(body['max_results'], 5);
      return http.Response('{"results":[]}', 200);
    });
    final terms = [
      '公开书目检索范围' * 100,
      '作者 @writer.official 的新书',
      '作者@青松的公开主页',
      'https://public.invalid/@author/books?lang=zh#references',
      '对比 [作者资料](https://public.invalid/a%20b) 和 http://public.invalid/',
      '第一行\n第二行\r\n第三行\t@writer',
      '100% 回收材料 https://public.invalid/topic?q=paper',
    ];
    for (final term in terms) {
      expect(await webLookup(mock, config, term, Completer<void>().future),
          isEmpty);
    }
    expect(sent, terms);
  });

  test('private markers are rejected before contacting the search provider',
      () async {
    var requests = 0;
    final mock = MockClient((req) async {
      requests++;
      return http.Response('{"results":[]}', 200);
    });
    for (final term in [
      ' ',
      'my-fixture-key',
      'Bearer synthetic-token',
      'user@example.invalid',
      'sk-fixture-private',
      'tvly-fixture-secret',
      '公开资料\nAuthorization: Bearer synthetic-token',
      'https://user:pass@example.invalid/',
      'https://username@localhost:443/books',
      '100% https://user%3Apass%40example.invalid/',
      'https://example.invalid/search?api_key=synthetic',
      'https://example.invalid/#access_token=synthetic',
      'https://example.invalid/?%74oken%3Dsynthetic',
      'https://example.invalid/?x=my-fixture-%6Bey',
      'https://example.invalid/?email=person%40example.invalid',
      'https://example.invalid/?X-Amz-Signature=synthetic',
      'https://example.invalid/\u0000hidden',
    ]) {
      await expectLater(
          webLookup(mock, config, term, Completer<void>().future),
          throwsA(isA<AiFailure>()
              .having((e) => e.code, 'code', 'search_query')
              .having((e) => e.message, 'message',
                  AiFailure.description('search_query'))),
          reason: term);
    }
    expect(requests, 0);
  });

  test('a large chunked response keeps the full URL, title and Unicode snippet',
      () async {
    final longUrl = 'https://example.invalid/@writer?q=' + 'a' * 3000;
    final title = '合成公开标题' * 60;
    final content = '第一行\n' + '合成段落💡 ' * 90000 + '\n末尾独有的证据';
    final rows = [
      {'url': longUrl, 'title': title, 'content': content},
      for (var i = 1; i <= 6; i++)
        {'url': 'https://example.invalid/$i', 'content': 'entry $i'}
    ];
    final bytes = utf8.encode(jsonEncode({'results': rows}));
    expect(bytes.length, greaterThan(1024 * 1024));
    final mock = MockClient.streaming((req, input) async {
      await input.drain<void>();
      final split = bytes.indexOf(0xf0) + 1;
      return http.StreamedResponse(
          Stream.fromIterable([
            bytes.sublist(0, split),
            bytes.sublist(split, 1024 * 1024),
            bytes.sublist(1024 * 1024),
          ]),
          200);
    });
    final result =
        await webLookup(mock, config, '书目', Completer<void>().future);
    expect(result.length, rows.length);
    expect(result.first['url'], longUrl);
    expect(result.first['title'], title);
    expect(result.first['snippet'], content);
    expect(result.last['title'], 'example.invalid');
    expect(result.last['snippet'], 'entry 6');
  });

  test('unsafe results cannot replace later public evidence or consume a probe',
      () async {
    const url = 'https://example.invalid/@writer';
    final rows = [
      {'url': 'https://name:private@example.invalid/'},
      {'url': 'https://example.invalid/link?token=private'},
      {'url': 'https://example.invalid:99999/'},
      {'url': 'file:///local'},
      {'url': url, 'content': 'my-fixture-key'},
      {'url': url, 'title': 'public', 'content': 'the actual evidence'},
      {'url': url, 'content': 'duplicate'},
      {'url': 'https://example.invalid/another'},
    ];
    final mock = MockClient((req) async {
      expect(jsonDecode(req.body)['max_results'], 1);
      return http.Response(jsonEncode({'results': rows}), 200);
    });
    final result = await webLookup(
        mock, config, 'title', Completer<void>().future,
        count: 1);
    expect(result.single, {
      'url': url,
      'title': 'public',
      'snippet': 'the actual evidence',
    });
  });
}
