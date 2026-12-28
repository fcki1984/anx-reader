import 'dart:async';

import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// A fresh chat for pointer tests that should not depend on other books.
class EmptyReaderHistory
    extends StateNotifier<AsyncValue<List<AiChatHistoryEntry>>>
    implements AiHistoryNotifier {
  EmptyReaderHistory() : super(const AsyncData([]));

  @override
  AiChatHistoryEntry? findById(String id) => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The history store chains disk reads, including those started by opening a
/// drawer. Leave the last future on a real clock while this test's simulated
/// clock can still advance. The next test will have a different fake clock.
Future<void> settleReaderHistory(WidgetTester tester) async {
  var ready = false;
  await tester.runAsync(() async {
    unawaited(AiHistoryStore.readHistory().then((_) {
      ready = true;
    }));
  });
  for (var i = 0; i < 100 && !ready; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
    await tester.pump();
  }
  expect(ready, isTrue, reason: 'Pending history reads did not finish');
}
