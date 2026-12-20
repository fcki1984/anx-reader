import 'package:flutter/painting.dart';
import 'package:integration_test/integration_test.dart';

import '../test/benchmarks/chat_baseline.dart' as chat;

class _Binding extends IntegrationTestWidgetsFlutterBinding {
  @override
  ImageCache createImageCache() => chat.ChatImageCache();
}

void main() {
  final binding = _Binding();
  chat.registerChatBenchmark(binding, (data) => binding.reportData = data);
}
