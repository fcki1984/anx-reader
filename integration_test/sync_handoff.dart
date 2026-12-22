import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/sync_handoff.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const step = String.fromEnvironment('HANDOFF_STEP');
  testWidgets('Android Sync v2 handoff ($step)', (tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    expect(Platform.isAndroid, isTrue);
    expect(step, isIn(['send', 'receive']));
    final harness = SyncHandoff(offline: false);
    addTearDown(harness.dispose);
    final input = step == 'send'
        ? <String, dynamic>{}
        : decodeHandoff(const String.fromEnvironment('HANDOFF_PAYLOAD'));
    final result = await harness.run(step,
        cloud: input['cloud'] as Json?, local: input['local'] as Json?);
    binding.reportData = {'step': step, ...result};
  });
}
