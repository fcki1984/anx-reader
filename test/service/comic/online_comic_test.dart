import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/comic/online_comic_source.dart';
import 'package:anx_reader/service/comic/online_reading_session.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;

import '../../support/cloud_test_server.dart';
import '../../support/cloud_wire_meter.dart';

typedef _Json = Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'native comic reads Web settings and locations, keeps newer writes and never replays',
      () async {
    final root = await Directory.systemTemp.createTemp('online-comic-');
    addTearDown(() => root.delete(recursive: true));
    final (server, origin) = await startCloudTestServer(root, 'server');
    addTearDown(() => stopCloudTestServer(server));
    final wire = await CloudWireMeter.open(origin);
    addTearDown(wire.close);
    final login = await CloudSyncClient.loginDevice(
        url: wire.url,
        password: cloudTestPassword,
        platform: 'android',
        deviceName: 'comic',
        useCertificateTrust: false);
    final client = CloudSyncClient(
        baseUrl: wire.url,
        token: login.token,
        deviceId: login.deviceId,
        libraryId: login.libraryId,
        generation: login.generation,
        useCertificateTrust: false);
    addTearDown(client.close);
    final gate = OnlineConnection(client, interval: Duration.zero);
    addTearDown(gate.dispose);
    expect(await gate.connect(), isTrue);
    final archive = Archive();
    for (var n = 1; n <= 4; n++) {
      final image = img.Image(width: n == 2 ? 200 : 80, height: 100);
      archive.addFile(ArchiveFile.bytes('$n.png', img.encodePng(image)));
    }
    final file = await File('${root.path}/book.cbz')
        .writeAsBytes(ZipEncoder().encodeBytes(archive));
    final key =
        (await gate.run(() => client.importBook(file)))['bookKey'] as String;
    final path = '/api/books/${Uri.encodeComponent(key)}';
    final digest = (await client.lookupBook(key))!.blob.fileSha256;
    final config = '$path/preferences?sha=$digest';

    final browser = await http.post(Uri.parse('$origin/api/auth/login'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'mode': 'web', 'password': cloudTestPassword}));
    expect(browser.statusCode, 200);
    final identity = jsonDecode(browser.body) as _Json;
    expect(identity['deviceId'], isNot(client.deviceId));
    Future<_Json> web(String target, [_Json? patch]) async {
      final request = http.Request(
          patch == null ? 'GET' : 'PATCH', Uri.parse('$origin$target'));
      request.headers.addAll({
        'Content-Type': 'application/json',
        'Cookie': browser.headers['set-cookie']!.split(';').first,
        'X-Anx-Client': 'web',
        'X-Anx-Device': identity['deviceId'],
        'X-Anx-Library': identity['libraryId'],
        'X-Anx-Generation': identity['generation'],
      });
      if (patch != null) request.body = jsonEncode(patch);
      final result = await http.Response.fromStream(await request.send());
      expect(result.statusCode, 200, reason: target);
      return jsonDecode(utf8.decode(result.bodyBytes)) as _Json;
    }

    var changed = 0;
    Future<OnlineComicSource> open() async {
      final book = await gate.run(() => client.lookupBook(key));
      final session =
          OnlineReadingSession(gate, book!, onChanged: () => changed++);
      addTearDown(session.finish);
      return OnlineComicSource.open(session);
    }

    final defaults = await OnlineComicOptions.load(gate);
    await defaults.save({'mode': 'rtl'});
    await defaults.save({'width': 84});
    expect((await web('/api/preferences/values/comicPdf'))['values'],
        containsPair('comicDefaultWidth', 84));
    final split = await web(config, {
      'patch': {'layout': 'split', 'trim': true},
      'revision': ''
    });
    await web('$path/progress', {
      'lastReadPosition': 'cbz:1:2:4:500000',
      'readingPercentage': .5,
      'baseProgressHlc': (await web(path))['progressHlc']
    });
    final first = await open();
    expect(
        (first.length, first.initial.page, first.initial.fraction), (4, 2, .5));
    expect((
      first.options.mode,
      first.options.width,
      first.options.layout,
      first.options.trim
    ), (
      'rtl',
      84,
      'split',
      true
    ));
    final decoded = img.decodeImage(await first.page(1))!;
    expect(decoded.width, greaterThan(decoded.height));
    first.displayed(2, 0, .375, false);
    await first.options.save({'width': 68});
    final before = await web(config);
    expect(before['revision'], isNot(split['revision']));
    expect(before['values'], {'layout': 'split', 'trim': true, 'width': 68});
    final restored = await web(path);
    expect(restored['lastReadPosition'], 'cbz:1:2:4:500000');
    expect(restored['lastReadAtIso'], isNotNull);
    await web(config, {
      'patch': {'width': 76},
      'revision': before['revision']
    });
    await first.options.save({'mode': 'ltr'});
    expect(first.options.canEdit, isFalse);
    expect((await web(config))['values'],
        {'layout': 'split', 'trim': true, 'width': 76});
    expect(gate.online, isTrue);
    first.displayed(2, 0, .375, true);
    first.displayed(2, .5, .5, true);
    first.displayed(3, 0, .75, true);
    await first.close();
    expect(changed, 0);
    expect((await web(path))['lastReadPosition'], 'cbz:1:3:4:0');
    debugPrint(
        'PASS file, manifest, Web half page and sparse overrides, stale revision, rapid page turns');

    final second = await open();
    await second.options.save(null);
    expect((
      second.options.mode,
      second.options.width,
      second.options.layout,
      second.options.trim
    ), (
      'rtl',
      84,
      'single',
      false
    ));
    final newer = await web('$path/progress', {
      'lastReadPosition': 'cbz:1:4:4:0',
      'readingPercentage': 1,
      'baseProgressHlc': (await web(path))['progressHlc']
    });
    second.displayed(2, .5, .5, true);
    second.displayed(1, 0, .25, true);
    await second.close();
    expect(changed, 1);
    expect((await web(path))['progressHlc'], newer['progressHlc']);
    expect((await web(path))['lastReadPosition'], 'cbz:1:4:4:0');

    for (final (method, endpoint, data) in [
      (
        'PATCH',
        'progress',
        {'lastReadPosition': 'cbz:1:1:4:0', 'readingPercentage': .25}
      ),
      ('POST', 'reading-time', {'deltaSeconds': 234}),
    ]) {
      await expectLater(
          gate.run(() => client.onlineJson(method, '$path/$endpoint',
              data: {...data, 'fileSha256': 'wrong'})),
          throwsA(isA<DioException>()
              .having((e) => e.response?.statusCode, 'edition rejected', 409)));
    }
    expect(gate.online, isTrue);
    final strip = await open();
    await strip.options.save({'mode': 'strip'});
    strip.displayed(3, .25, 2.25 / 4, true);
    await strip.close();
    expect((await web(path))['lastReadPosition'], 'cbz:1:3:4:250000');
    expect((await web(path))['readingPercentage'], 2.25 / 4);
    debugPrint(
        'PASS Web progress wins, SHA guards, strip exit flush and per-volume reset');

    final timed = await open();
    timed.displayed(3, .25, 2.25 / 4, false);
    await Future<void>.delayed(const Duration(milliseconds: 5100));
    wire.reset();
    wire.dropNextReply = true;
    await Future.wait([timed.close(), timed.close()]);
    expect(gate.online, isFalse);
    expect(wire.requests, ['POST $path/reading-time']);
    final seconds = (await web(path))['totalReadingSeconds'] as int;
    expect(seconds, inInclusiveRange(5, 14));
    expect(await gate.connect(), isTrue);
    await timed.close();
    timed.displayed(1, 0, 0, true);
    await timed.options.save({'width': 77});
    expect(wire.requests, ['POST $path/reading-time', 'GET /api/auth/me']);
    expect((await web(path))['totalReadingSeconds'], seconds);
    final resumed = await open();
    expect((resumed.initial.page, resumed.initial.fraction), (3, .25));
    expect(resumed.options.width, 84);
    expect(changed, 1);
    // Drop a confirmed page turn on its way back to Flutter. Authoritative
    // readback on the next visit must include a later turn from the browser.
    wire.reset();
    resumed.displayed(3, .25, 2.25 / 4, false);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(wire.requests, ['POST $path/opened']);
    wire.dropNextReply = true;
    resumed.displayed(3, .5, 2.5 / 4, true);
    await resumed.close();
    expect(gate.online, isFalse);
    final lost = await web(path);
    expect(lost['lastReadPosition'], 'cbz:1:3:4:500000');
    await web('$path/progress', {
      'lastReadPosition': 'cbz:1:4:4:0',
      'readingPercentage': 1,
      'baseProgressHlc': lost['progressHlc']
    });
    expect(await gate.connect(), isTrue);
    resumed.displayed(3, 0, .5, true);
    await resumed.close();
    expect(wire.requests,
        ['POST $path/opened', 'PATCH $path/progress', 'GET /api/auth/me']);
    final current = await open();
    expect(current.initial.page, 4);
    expect(current.initial.fraction, 0);
    debugPrint(
        'PASS lost progress acknowledgement, browser readback wins on reconnect');
    debugPrint(
        'PASS lost reading time acknowledgement, $seconds seconds counted once, no replay after reconnect');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
