import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('rapid-ocr-threads-');
    app = AnxCloudApp(dataDir: root.path);
  });

  tearDown(() async {
    await app.close();
    await root.delete(recursive: true);
  });

  test('defaults to one and persists only supported thread counts', () async {
    expect(app.servicesConfig.rapidOcrThreads, 1);
    expect(app.servicesConfig.loadMaskedConfig()['rapidOcr'], {'threads': 1});

    for (final threads in [2, 4, 1]) {
      await app.servicesConfig.updateConfig(
        incoming: {
          'rapidOcr': {'threads': threads}
        },
        sourceDevice: 'settings',
      );
      expect(app.servicesConfig.rapidOcrThreads, threads);
      expect(app.servicesConfig.loadMaskedConfig()['rapidOcr'],
          {'threads': threads});
    }
  });

  test('rejects unsupported, fractional and extra RapidOCR settings', () async {
    for (final settings in [
      {'threads': 0},
      {'threads': 3},
      {'threads': 8},
      {'threads': 2.0},
      {'threads': '2'},
      {'threads': 2, 'workers': 2},
      <String, Object?>{},
    ]) {
      await expectLater(
        app.servicesConfig.updateConfig(
          incoming: {'rapidOcr': settings},
          sourceDevice: 'settings',
        ),
        throwsFormatException,
        reason: settings.toString(),
      );
      expect(app.servicesConfig.rapidOcrThreads, 1);
    }
  });

  test('changing OCR threads preserves unrelated cloud service settings',
      () async {
    await app.servicesConfig.updateConfig(
      incoming: {
        'translate': {
          'provider': 'custom',
          'baseUrl': 'https://translate.invalid'
        },
      },
      sourceDevice: 'settings',
    );
    final before = app.servicesConfig.loadRawConfig()['translate'];
    await app.servicesConfig.updateConfig(
      incoming: {
        'rapidOcr': {'threads': 4}
      },
      sourceDevice: 'settings',
    );
    expect(app.servicesConfig.loadRawConfig()['translate'], before);
    expect(app.servicesConfig.rapidOcrThreads, 4);
  });
}
