import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/page/online/online_appearance.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Library extends CloudSyncClient {
  _Library([String id = 'one'])
      : super(
            baseUrl: 'https://reader.invalid',
            deviceId: 'native',
            token: 'test',
            libraryId: id,
            generation: 'initial',
            useCertificateTrust: false);

  Map<String, dynamic> appearance = {}, shelf = {}, legacy = {};
  List<CloudAssetInfo> fonts = [];
  Uint8List? bytes;
  int legacyCalls = 0, assetCalls = 0, downloads = 0;

  @override
  Future<Map<String, dynamic>> onlineJson(String method, String path,
      {Map<String, dynamic>? data, Map<String, String>? headers}) async {
    expect((method, path), ('GET', '/api/preferences/values/appearance'));
    return {'values': appearance};
  }

  @override
  Future<Map<String, dynamic>> shelfPreferences() async => shelf;

  @override
  Future<Map<String, dynamic>> getPreferenceGroup(String group) async {
    expect(group, 'web_appearance');
    legacyCalls++;
    return {'payload': legacy};
  }

  @override
  Future<List<CloudAssetInfo>> listAssets(String kind) async {
    expect(kind, 'font');
    assetCalls++;
    return fonts;
  }

  @override
  Future<Uint8List?> onlineFont(
      String name, String sha256Hex, int sizeBytes) async {
    downloads++;
    return bytes;
  }

  void select(String name, Uint8List file, {String? version, int? size}) {
    appearance['interfaceFont'] = FontModel.cssFamilyForFileName(name);
    bytes = file;
    fonts = [
      CloudAssetInfo(
          name: name,
          mimeType: 'font/ttf',
          sha256: version ?? sha256.convert(file).toString(),
          sizeBytes: size ?? file.length)
    ];
  }
}

Future<ThemeData> _render(WidgetTester t, OnlineAppearance appearance,
    {Brightness brightness = Brightness.light,
    bool systemReduced = false}) async {
  late ThemeData theme;
  await t.pumpWidget(MaterialApp(
    theme: ThemeData.dark().copyWith(primaryColor: Colors.pink),
    home: MediaQuery(
      data: MediaQueryData(
          platformBrightness: brightness, disableAnimations: systemReduced),
      child: Builder(builder: (outer) {
        expect(Theme.of(outer).primaryColor, Colors.pink);
        return appearance.wrap(outer, Builder(builder: (inner) {
          expect(MediaQuery.disableAnimationsOf(inner),
              systemReduced || appearance.reduceMotion);
          theme = Theme.of(inner);
          return const Scaffold(body: Text('Cloud interface'));
        }));
      }),
    ),
  ));
  expect(t.takeException(), isNull);
  return theme;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
      'cloud overrides legacy per field and leaves outer theme independent',
      (t) async {
    final client = _Library()
      ..appearance = {
        'themeMode': 'dark',
        'eInkMode': false,
        'trueDarkMode': true
      }
      ..legacy = {
        'paletteId': 'sea',
        'themeMode': 'light',
        'showStatisticsTab': false,
        'eInk': true,
        'showNotesTab': false,
        'showAiTab': false
      }
      ..shelf = {
        'bottomNavigatorShowAI': true,
        'autoHideBottomBar': true,
        'openBookAnimation': false
      };
    addTearDown(client.close);
    final prefs = await OnlineAppearance.load(client);
    expect(prefs.showAi, isTrue);
    expect(prefs.showNotes, isFalse);
    expect(prefs.showStatistics, isFalse);
    expect(prefs.reduceMotion, isFalse);
    expect(prefs.openBookAnimation, isFalse);
    expect(prefs.autoHideBottomBar, isTrue);
    final theme = await _render(t, prefs);
    expect(theme.brightness, Brightness.dark);
    expect(theme.colorScheme.primary, Color(ReaderPalette.sea.nightPrimary));
    expect(theme.scaffoldBackgroundColor, Colors.black);
    expect(theme.colorScheme.surfaceContainer, const Color(0xff111111));
    expect(client.assetCalls, 0);
    expect(client.legacyCalls, 1);
  });

  testWidgets(
      'shared settings cover system brightness, all palettes, custom seed, e-ink and motion',
      (t) async {
    final client = _Library()
      ..appearance = {
        'themeMode': 'system',
        'eInkMode': false,
        'trueDarkMode': false,
        'reduceMotion': false
      }
      ..shelf = {
        'bottomNavigatorShowStatistics': true,
        'bottomNavigatorShowAI': false,
        'bottomNavigatorShowNote': true
      };
    addTearDown(client.close);
    for (final palette in ReaderPalette.values) {
      client.appearance['themeColor'] = palette.seed;
      final prefs = await OnlineAppearance.load(client);
      expect(prefs.showAi, isFalse);
      expect(prefs.showNotes && prefs.showStatistics && prefs.openBookAnimation,
          isTrue);
      final light = await _render(t, prefs);
      final dark = await _render(t, prefs, brightness: Brightness.dark);
      expect(light.colorScheme.primary, Color(palette.seed));
      expect(dark.colorScheme.primary, Color(palette.nightPrimary));
      expect(light.scaffoldBackgroundColor, Color(palette.background));
      expect(dark.scaffoldBackgroundColor, Color(palette.nightBackground));
    }
    client.appearance['themeColor'] = 0x00fffaaa;
    final custom = await _render(t, await OnlineAppearance.load(client),
        systemReduced: true);
    expect(custom.colorScheme.primary,
        ColorScheme.fromSeed(seedColor: const Color(0xfffffaaa)).primary);
    client.appearance['eInkMode'] = true;
    final ink = await OnlineAppearance.load(client);
    expect(ink.reduceMotion, isTrue);
    final paper = await _render(t, ink, brightness: Brightness.dark);
    expect(paper.colorScheme.primary, Colors.black);
    expect(paper.colorScheme.surface, Colors.white);
    expect(paper.brightness, Brightness.light);
    expect(client.legacyCalls, 0);
    expect(client.assetCalls, 0);
  });

  testWidgets(
      'only selected versioned fonts load, failures fall back without a write',
      (t) async {
    final client = _Library();
    addTearDown(client.close);
    Future<String?> face() async =>
        (await _render(t, await OnlineAppearance.load(client)))
            .textTheme
            .bodyMedium!
            .fontFamily;
    final system = await face();
    expect(client.assetCalls, 0);
    client.appearance['interfaceFont'] =
        FontModel.cssFamilyForFileName('SourceHanSerifSC-Regular.otf');
    expect(await face(), 'SourceHanSerif');
    client.select('test.ttf', Uint8List(20), version: '');
    expect(await face(), system);
    client.select('test.ttf', Uint8List(20), size: (32 << 20) + 1);
    expect(await face(), system);
    client.appearance['interfaceFont'] =
        FontModel.cssFamilyForFileName('not-listed.ttf');
    expect(await face(), system);
    expect(client.downloads, 0);
    client.select('test.ttf', Uint8List(20));
    expect(await face(), system);
    expect(client.downloads, 1);
    client.bytes = null;
    expect(await face(), system);
    expect(client.downloads, 2);
    expect(client.appearance['interfaceFont'],
        FontModel.cssFamilyForFileName('test.ttf'));
  });

  testWidgets(
      'font installation coalesces, refreshes the version and isolates libraries',
      (t) async {
    final client = _Library(), other = _Library('two');
    addTearDown(client.close);
    addTearDown(other.close);
    final fonts = await t.runAsync(() async {
      final root = Platform.environment['FLUTTER_ROOT']!;
      Future<Uint8List> read(String variant) =>
          File('$root/bin/cache/artifacts/material_fonts/Roboto-$variant.ttf')
              .readAsBytes();
      final regular = await read('Regular');
      client.select('Fixture.ttf', regular);
      final first = await Future.wait(
          [OnlineAppearance.load(client), OnlineAppearance.load(client)]);
      final refresh = await OnlineAppearance.load(client);
      other.select('Fixture.ttf', regular);
      final second = await OnlineAppearance.load(other);
      client.select('Fixture.ttf', await read('Bold'));
      final updated = await OnlineAppearance.load(client);
      return [...first, refresh, second, updated];
    });
    final faces = <String?>[];
    for (final font in fonts!) {
      faces.add((await _render(t, font)).textTheme.bodyMedium!.fontFamily);
    }
    expect(faces.first, startsWith('AnxCloudUI'));
    expect(faces.take(3).toSet().length, 1);
    expect(faces.toSet().length, 3);
    expect(client.downloads, 2);
    expect(other.downloads, 1);
  });
  test(
      'production client reads only scoped preferences and versioned, bounded font bytes',
      () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    const name = '云 字体+.ttf';
    final selected = FontModel.cssFamilyForFileName(name);
    final bytes = Uint8List.fromList(List.generate(32, (i) => i));
    final version = sha256.convert(bytes).toString();
    var mode = 'ok';
    final requests = <Uri>[];
    server.listen((request) async {
      final uri = request.uri;
      requests.add(uri);
      expect(request.method, 'GET');
      expect(request.headers.value('Authorization'), 'Bearer mock');
      expect(request.headers.value('X-Anx-Library'), 'library');
      expect(request.headers.value('X-Anx-Generation'), 'generation');
      final reply = request.response;
      reply.headers.contentType = ContentType.json;
      if (uri.path == '/api/preferences/values/appearance') {
        reply.write(jsonEncode({
          'values': {'themeColor': 0xff4055a1, 'interfaceFont': selected}
        }));
      } else if (uri.path == '/api/preferences/values/shelf') {
        reply.write('{"values":{"bottomNavigatorShowNote":false}}');
      } else if (uri.path == '/api/sync/preferences/web_appearance') {
        reply.write('{"payload":{"showAiTab":false,"showNotesTab":true}}');
      } else if (uri.path == '/api/assets/font') {
        reply.write(jsonEncode({
          'kind': 'font',
          'items': [
            {'name': name, 'sha256': version, 'sizeBytes': bytes.length}
          ]
        }));
      } else if (uri.pathSegments.last == name) {
        expect(uri.queryParameters, {'v': version});
        if (mode == 'library_changed' || mode == 'asset_changed') {
          reply.statusCode = 409;
          reply.write(jsonEncode({'error': mode}));
        } else if (mode == 'revoked' || mode == 'missing') {
          reply.statusCode = mode == 'revoked' ? 401 : 404;
        } else {
          reply.headers.contentType = ContentType.binary;
          reply.headers.set(
              HttpHeaders.etagHeader, mode == 'etag' ? '"old"' : '"$version"');
          reply.add(mode == 'digest' ? Uint8List(32) : bytes);
          if (mode == 'oversized') {
            await reply.flush();
            reply.add([42]);
          }
        }
      } else {
        reply.statusCode = 404;
      }
      await reply.close();
    });
    final client = CloudSyncClient(
        baseUrl: 'http://127.0.0.1:${server.port}',
        token: 'mock',
        deviceId: 'device',
        libraryId: 'library',
        generation: 'generation',
        useCertificateTrust: false);
    addTearDown(client.close);
    Future<Uint8List?> get() => client.onlineFont(name, version, bytes.length);
    final appearance = await OnlineAppearance.load(client);
    expect(appearance.showAi || appearance.showNotes, isFalse);
    expect(requests, hasLength(5));
    expect(await client.onlineFont(name, '', bytes.length), isNull);
    expect(await client.onlineFont(name, version, (32 << 20) + 1), isNull);
    expect(
        await client.onlineFont('../bad.ttf', version, bytes.length), isNull);
    expect(requests, hasLength(5));
    expect(await get(), bytes);
    for (mode in ['digest', 'etag', 'missing', 'asset_changed']) {
      expect(await get(), isNull, reason: mode);
    }
    mode = 'oversized';
    await expectLater(get(), throwsFormatException);
    final fallback = await OnlineAppearance.load(client);
    expect(fallback.showAi || fallback.showNotes, isFalse);
    for (mode in ['library_changed', 'revoked']) {
      await expectLater(OnlineAppearance.load(client),
          throwsA(isA<CloudAuthRevokedException>()));
    }
  });
}
