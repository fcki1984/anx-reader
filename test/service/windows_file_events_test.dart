import 'dart:async';

import 'package:anx_reader/service/receive_file/windows_file_events.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.anxcye.anx_reader/windows_file_events');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const codec = StandardMethodCodec();

  testWidgets(
      'Windows wakes only on file arrival and never delivers across a switch',
      (t) async {
    final native = <String>['first.epub'];
    int drains = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'takePending');
      drains++;
      final result = List.of(native);
      native.clear();
      return result;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      WindowsFileEvents.resetForTest();
      LibraryWorkspace.simulateRestart();
    });
    Future<void> launch(String path) async {
      native.add(path);
      final result = Completer<void>();
      await messenger.handlePlatformMessage(
          channel.name,
          codec.encodeMethodCall(const MethodCall('filesAvailable')),
          (_) => result.complete());
      await result.future;
      await t.pump();
    }

    expect(
        await WindowsFileEvents.initialize(platform: AnxPlatformEnum.android),
        isEmpty);
    expect(drains, 0);
    expect(
        await WindowsFileEvents.initialize(platform: AnxPlatformEnum.windows),
        ['first.epub']);
    await launch('before-shelf.pdf');
    final delivered = <String>[];
    final events = WindowsFileEvents.files.listen(delivered.addAll);
    addTearDown(events.cancel);
    await t.pump();
    expect(delivered, ['before-shelf.pdf']);
    await launch('附加.cbz');
    expect(delivered, ['before-shelf.pdf', '附加.cbz']);
    expect(LibraryWorkspace.beginChange(busy: false), isTrue);
    await launch('during-switch.epub');
    LibraryWorkspace.finishChange();
    await t.pump(const Duration(minutes: 5));
    expect(drains, 4);
    expect(delivered, ['before-shelf.pdf', '附加.cbz']);
    await launch('after-switch.epub');
    expect(delivered.last, 'after-switch.epub');
    expect(delivered, isNot(contains('during-switch.epub')));
  });
}
