import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/tts/aliyun/aliyun_tts_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final provider = AliyunTtsProvider();
  const shanghai = 'https://nls-gateway-cn-shanghai.aliyuncs.com/stream/v1/tts';
  const beijing = 'https://nls-gateway-cn-beijing.aliyuncs.com/stream/v1/tts';

  void configure(String secret, {String url = shanghai, String app = 'a'}) =>
      provider.saveConfig({
        'accessKeyId': 'id',
        'accessKeySecret': secret,
        'appkey': app,
        'url': url,
      });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  http.Response token(String id) => http.Response(
      jsonEncode({
        'Token': {'Id': id, 'ExpireTime': 4102444800}
      }),
      200);
  Future<void> speak() => provider.speak('原文', null, 1.3, 0.6);

  test(
      'token is scoped to account, app and endpoint, including concurrent synthesis',
      () async {
    var refreshes = 0;
    final posted = <String>[];
    await http.runWithClient(() async {
      configure('one');
      await Future.wait([speak(), speak()]);
      await speak();
      configure('two');
      await speak();
      configure('two', url: beijing);
      await speak();
      configure('two', url: beijing, app: 'b');
      await speak();
      expect(refreshes, 4);
      expect(posted, ['1', '1', '1', '2', '3', '4']);
    },
        () => MockClient((req) async {
              if (req.method == 'GET') return token('${++refreshes}');
              final body = jsonDecode(utf8.decode(req.bodyBytes));
              posted.add(body['token'] as String);
              expect(body['speech_rate'], 150);
              expect(body['pitch_rate'], -200);
              expect(body['text'], '原文');
              expect(req.url.toString(), refreshes < 3 ? shanghai : beijing);
              return http.Response.bytes([1], 200,
                  headers: {'content-type': 'audio/mpeg'});
            }));
  });

  test('an old refresh finishing last cannot speak or replace the new token',
      () async {
    final old = Completer<http.Response>();
    final started = Completer<void>();
    var refreshes = 0;
    final posted = <String>[];
    await http.runWithClient(() async {
      configure('old');
      final late = expectLater(speak(), throwsException);
      await started.future;
      configure('new', url: beijing);
      await speak();
      old.complete(token('old'));
      await late;
      await speak();
      expect(posted, ['new', 'new']);
      expect(refreshes, 2);
    },
        () => MockClient((req) async {
              if (req.method == 'GET') {
                if (++refreshes == 1) {
                  started.complete();
                  return old.future;
                }
                return token('new');
              }
              posted.add(jsonDecode(req.body)['token'] as String);
              return http.Response.bytes([1], 200,
                  headers: {'content-type': 'audio/mpeg'});
            }));
  });

  test('switching away during token refresh does not send the book text',
      () async {
    configure('cancel-before-post');
    var active = true;
    final result = await http.runWithClient(
        () => provider.speak('private', null, 1, 1, current: () => active),
        () => MockClient((req) async {
              expect(req.method, 'GET');
              active = false;
              return token('discarded');
            }));
    expect(result, isEmpty);
  });

  test('unknown endpoints are rejected before creating a token', () async {
    configure('fixture', url: 'https://reader.invalid/tts');
    await http.runWithClient(() => expectLater(speak(), throwsException),
        () => MockClient((_) async => fail('unexpected network request')));
  });
}
