import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/cloud_services_config.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late CloudServicesConfigStore config;
  const choice = {'id': 'library', 'model': 'companion', 'effort': 'low'};
  const primary = {'id': 'library', 'model': 'read'};
  const secret = 'fixture-server-key';
  const provider = {
    'id': 'library',
    'model': 'read',
    'models': ['read', 'companion'],
    'apiKey': secret,
    'baseUrl': 'http://127.0.0.1:9/v1',
    'protocol': 'openai',
  };
  Future<Map> edit(Map<String, dynamic> changes) async {
    final (_, response) = await config
        .updateConfig(incoming: {'ai': changes}, sourceDevice: 'settings');
    expect(jsonEncode(response), isNot(contains(secret)));
    return response['ai'] as Map;
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('anx-optional-picks-');
    app = AnxCloudApp(dataDir: root.path);
    config = app.servicesConfig;
    await edit({
      'activeProviderId': 'library',
      'providers': [provider]
    });
  });
  tearDown(() async {
    await app.close();
    root.deleteSync(recursive: true);
  });
  test('optional picks survive restart without changing routes or grants',
      () async {
    final ai = await edit({
      'optionalModels': {
        for (final name in CloudServicesConfigStore.optionalTasks) name: choice
      },
    });
    final hints = ai['optionalModels'] as Map;
    expect(
        hints.keys,
        unorderedEquals(
            ['bookAgent', 'webAgent', 'followUp', 'memory', 'compression']));
    for (final entry in hints.entries) {
      expect(
          entry.value,
          entry.key.endsWith('Agent')
              ? {'id': 'library', 'model': 'companion'}
              : choice);
    }
    expect(ai['routes'], isEmpty);
    expect(ai['scenes'].values, everyElement(primary));
    expect(ai['efforts'], isEmpty);
    await app.close();
    app = AnxCloudApp(dataDir: root.path);
    config = app.servicesConfig;
    expect(config.loadMaskedConfig()['ai']['optionalModels'], hints);
    expect((await edit({'rpm': 10}))['optionalModels'], hints);
    expect((await edit({'optionalModels': {}}))['optionalModels'], isNull);
    expect(config.forScene('chat')?['model'], 'read');
  });
  test('invalid references never partially update the service catalog',
      () async {
    await edit({
      'optionalModels': {'memory': choice}
    });
    final old = config.loadMaskedConfig();
    for (final bad in [
      {
        'memory': {...choice, 'enabled': true}
      },
      {
        'followUp': {...choice, 'apiKey': 'some-key'}
      },
      {'ocr': choice},
      {
        'compression': {...choice, 'model': 'missing'}
      },
      {
        'bookAgent': {...choice, 'id': 'other'}
      },
      {
        'webAgent': {...choice, 'effort': 'nonsense'}
      },
    ]) {
      await expectLater(
          edit({'optionalModels': bad, 'rpm': 500}), throwsFormatException);
      expect(config.loadMaskedConfig(), old);
    }
    // Older clients know only providers. A removed model must not become
    // authorized on the default chat destination or leave a stale choice.
    final reduced = await edit({
      'providers': [
        {
          ...provider,
          'models': ['read']
        }
      ],
    });
    expect(reduced['optionalModels'], isNull);
    expect(reduced['scenes'].values, everyElement(primary));
    expect(reduced['routes'], isEmpty);
  });
}
