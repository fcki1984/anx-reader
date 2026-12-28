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
  test('task defaults follow the real protocol and stop without reviving hints',
      () async {
    const tasks = CloudServicesConfigStore.optionalTasks;
    final legacy = {for (final name in tasks) name: choice};
    await edit({'optionalModels': legacy});
    for (final name in tasks) {
      expect(config.forTask(name), isNull);
    }
    final modelProvider = {
      ...provider,
      'models': ['read', 'companion', 'gpt-4o', 'other'],
      'modelProtocols': {'companion': 'responses', 'other': 'gemini'},
    };
    final result = await edit({
      'providers': [modelProvider],
      'taskDefaults': legacy,
    });
    expect(result['taskDefaults'], legacy);
    expect(result['scenes'].values, everyElement(primary));
    for (final name in tasks) {
      final worker = config.forTask(name, expected: '["library","companion"]');
      expect(worker?['model'], 'companion');
      expect(worker?['protocol'], 'responses');
      expect(worker?['effort'], 'low');
      expect(config.forTask(name, expected: '["library","read"]'), isNull);
    }
    final available = config.loadMaskedConfig();
    for (final bad in [
      {'unknown': choice},
      {
        'bookAgent': {...choice, 'enabled': true}
      },
      {
        'webAgent': {...choice, 'id': 'missing'}
      },
      {
        'memory': {...choice, 'model': 'gone'}
      },
      {
        'compression': {...choice, 'effort': 'huge'}
      },
      {
        'followUp': {...choice, 'apiKey': 'ignored'}
      },
    ]) {
      await expectLater(
          edit({'taskDefaults': bad, 'rpm': 4}), throwsFormatException);
      expect(config.loadMaskedConfig(), available);
    }
    await edit({
      'taskDefaults': {
        ...legacy,
        'memory': {...choice, 'model': 'other'},
        'webAgent': {...choice, 'model': 'gpt-4o'},
      }
    });
    expect(config.forTask('memory')?['protocol'], 'gemini');
    expect(config.forTask('memory')?['effort'], 'auto');
    expect(config.forTask('webAgent')?['effort'], 'auto');
    await edit({
      'providers': [
        {...modelProvider, 'enabled': false}
      ]
    });
    expect(config.forTask('bookAgent'), isNull);
    final reduced = await edit({
      'providers': [
        {
          ...provider,
          'enabled': true,
          'models': ['read']
        }
      ]
    });
    expect(reduced['taskDefaults'], {for (final name in tasks) name: null});
    await edit({
      'providers': [provider],
      'optionalModels': legacy
    });
    await app.close();
    app = AnxCloudApp(dataDir: root.path);
    config = app.servicesConfig;
    expect(config.forScene('chat')?['model'], 'read');
    for (final name in tasks) {
      expect(config.forTask(name), isNull);
    }
    await edit({'taskDefaults': legacy});
    final stopped = await edit({'taskDefaults': {}});
    expect(stopped['taskDefaults'], {for (final name in tasks) name: null});
    expect(stopped['optionalModels'], isNotEmpty);
    expect(config.forTask('bookAgent'), isNull);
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
