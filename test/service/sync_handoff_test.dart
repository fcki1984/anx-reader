import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../fixtures/sync_handoff/books.dart';
import '../support/sync_handoff.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const windows = bool.fromEnvironment('HANDOFF_WINDOWS');
  test(
      windows
          ? 'Windows consumes the Android emulator snapshot'
          : 'Offline Sync v2 handoff with independent SQLite libraries and a restored sender',
      () async {
    final harness = SyncHandoff(offline: !windows);
    addTearDown(harness.dispose);
    if (windows) {
      final cloud =
          jsonDecode(await File('handoff/android-cloud.json').readAsString())
              as Json;
      final output = await harness.run('windows', cloud: cloud);
      await File('handoff/windows-cloud.json')
          .writeAsString(jsonEncode(output['cloud']));
      return;
    }
    final phone = await harness.run('send');
    final desktop = await harness.run('windows', cloud: phone['cloud']);
    final packed = base64Encode(gzip.encode(utf8.encode(jsonEncode({
      'local': phone['local'],
      'cloud': desktop['cloud'],
    }))));
    expect(packed.length, lessThan(80000));
    final input = decodeHandoff(packed);
    await harness.run('receive', cloud: input['cloud'], local: input['local']);
    if (const bool.fromEnvironment('HANDOFF_EXPORT')) {
      final root =
          await Directory('build/sync-handoff').create(recursive: true);
      for (final entry in {
        'phone': phone['cloud'],
        'desktop': desktop['cloud'],
        'positions': readingSample
      }.entries) {
        await File('${root.path}/${entry.key}.json').writeAsString(
            const JsonEncoder.withIndent('  ').convert(entry.value));
      }
      final file = File('${root.path}/$epubPath');
      await file.parent.create();
      await file.writeAsBytes(base64Decode(phone['local'][epubPath]));
    }
  });
}
