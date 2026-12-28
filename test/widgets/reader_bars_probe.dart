import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Record the requested status visibility independently of the navigation bar.
List<bool> statusVisibility(WidgetTester tester) {
  const channel = MethodChannel('com.anxcye.anx_reader/reader_bars');
  final visible = <bool>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    if (call.method != 'setStatusHidden') throw StateError(call.method);
    visible.add(!(call.arguments as bool));
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return visible;
}
