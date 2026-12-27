import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import '../support/sync_handoff.dart';

void main() {
  test('cloud handoff preserves both offline edits and independent progress',
      () async {
    final h = SyncHandoff();
    if (const bool.fromEnvironment('HANDOFF_WINDOWS')) {
      expect(Platform.isWindows, isTrue);
      final received =
          jsonDecode(await File('handoff/android-cloud.json').readAsString())
              as Json;
      final output = h.run('windows', cloud: received);
      await File('handoff/windows-cloud.json')
          .writeAsString(jsonEncode(output['cloud']), flush: true);
      return;
    }
    final phone = jsonDecode(jsonEncode(h.run('send'))) as Json;
    final laptop = h.run('windows', cloud: phone['cloud']);
    final response = decodeHandoff(base64Encode(gzip.encode(
        utf8.encode(jsonEncode({...laptop, 'local': phone['local']})))));
    expect(
        h.run('receive',
            cloud: response['cloud'], local: response['local'])['verified'],
        isTrue);
  });
}
