import 'package:anx_reader/utils/log/common.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dio/dio.dart';
import 'package:webdav_client/webdav_client.dart' as dav;

void main() {
  test('diagnostics redact credentials and request URLs', () {
    final text = AnxLog.redact(
        'GET https://one.invalid/private?token=hidden\nAuthorization: Basic hidden\n{"apiKey":"hidden"}\nBearer hidden');
    expect(text, isNot(contains('hidden')));
    expect(text, isNot(contains('one.invalid')));
    expect(text, contains('GET'));
  });
  for (final entry in [
    ('relative', 'GET', '../file', 2, true),
    ('port', 'GET', 'https://one.invalid:8443/file', 2, true),
    ('cross', 'GET', 'https://two.invalid/file', 2, true),
    ('foreign auth', 'GET', 'https://two.invalid/file', 2, false),
    ('downgrade', 'GET', 'http://one.invalid/file', 1, false),
    ('write', 'PUT', 'https://two.invalid/file', 1, false),
    ('loop', 'GET', '/file', 6, false),
    ('auth retry', 'GET', '/file', 2, false),
    ('stream', 'PUT', '/file', 1, false),
  ]) {
    test('WebDAV ${entry.$1}', () async {
      final c = dav.newClient('https://one.invalid/dav');
      final name = entry.$1;
      if (name != 'auth retry')
        c.auth = const dav.BasicAuth(user: 'sample', pwd: 'fixture');
      c.c.options.headers['Cookie'] = 'fixture';
      final requests = <RequestOptions>[];
      c.c.interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
        requests.add(request);
        final auth = name == 'auth retry' ||
            name == 'foreign auth' && requests.length > 1;
        handler.resolve(Response(
            requestOptions: request,
            statusCode: auth
                ? 401
                : requests.length == 1 || name == 'loop'
                    ? 302
                    : 200,
            headers: Headers.fromMap({
              'location': [entry.$3],
              'www-authenticate': ['Basic realm="test"']
            })));
      }));
      final result = c.c.req(c, entry.$2, '/sub/file',
          data: name == 'stream'
              ? Stream.value([1])
              : name == 'write'
                  ? 'fixture'
                  : null,
          optionsHandler: (o) => o.headers!['X-Token'] = 'fixture');
      if (entry.$5) {
        expect((await result).statusCode, 200);
      } else {
        await expectLater(result, throwsA(anything));
      }
      expect(requests, hasLength(entry.$4));
      for (final r in requests) {
        final local = r.uri.origin == 'https://one.invalid';
        final names = r.headers.keys.map((k) => k.toLowerCase());
        expect(names.contains('authorization'),
            local && (name != 'auth retry' || r == requests.last));
        expect(names.contains('cookie'), local);
        expect(names.contains('x-token'), local);
        expect(r.followRedirects, false);
      }
      if (name == 'relative') expect(requests.last.uri.path, '/dav/file');
    });
  }
}
