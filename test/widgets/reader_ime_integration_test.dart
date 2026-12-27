import 'dart:async';

import 'package:anx_reader/widgets/reading_page/reader_keyboard.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../integration_test/reader_motion.dart';

/// Replay the AVD protocol in the actual integration test. Platform events
/// arrive outside the guarded tester calls, including during tester.pump().
class _ImeBinding extends AutomatedTestWidgetsFlutterBinding {
  @override
  bool get registerTestTextInput => false;

  bool lateBounds = false;
  bool finishOpening = false;
  bool disconnect = false;
  int? _client;
  TextEditingValue? _editing;
  int _attaches = 0;
  int _extraHides = 0;
  bool _requested = false;
  int _revision = 0;
  int _opens = 0;
  int _hides = 0;
  final _interrupted = <double>[];
  final _commands = <String>[];

  @override
  void reset() {
    super.reset();
    _requested = false;
    _client = null;
    _editing = null;
    _attaches = _extraHides = 0;
    _opens = _hides = 0;
    _commands.clear();
    _interrupted.clear();
    final view = platformDispatcher.views.single;
    view.devicePixelRatio = 2.625;
    view.physicalSize = const Size(1080, 2250);
    view.viewPadding = const FakeViewPadding(top: 128);
    view.padding = const FakeViewPadding(top: 128);

    // Keep platform timers in the test's outer zone. Scheduling them in
    // tap()'s zone can hide a guarded expect() in an IME observer.
    final host = Zone.current;
    defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.textInput,
        (call) async {
      if (call.method == 'TextInput.setClient') {
        _client = (call.arguments as List).first as int;
        _attaches++;
      } else if (call.method == 'TextInput.setEditingState') {
        _editing = TextEditingValue.fromJSON(
            Map<String, dynamic>.from(call.arguments as Map));
      } else if (call.method == 'TextInput.clearClient') {
        _client = null;
        _editing = null;
      } else if (call.method == 'TextInput.hide' &&
          !_requested &&
          _opens > 0 &&
          _opens < 4) {
        _extraHides++;
      }
      if (call.method == 'TextInput.show' || call.method == 'TextInput.hide') {
        host.run(() => _request(call.method == 'TextInput.show'));
      }
      return null;
    });
    addTearDown(() {
      defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.textInput, null);
      view.reset();
      expect((_opens, _hides), (4, 4));
      expect(_interrupted, [663.0, 38.0]);
      expect(_extraHides, 0,
          reason: 'A new tap must not compete with another hide after Back');
      // When Android keeps the connection, only the Flutter Back reversal
      // loses editor focus. When Android closes it, every tap reconnects.
      expect(_attaches, disconnect ? 4 : 2);
      expect(_commands, [
        'hide',
        if (const bool.fromEnvironment('TEST_READER_MOTION')) 'type',
        'hide',
        'close',
        if (const bool.fromEnvironment('TEST_BACK_GESTURE')) ...[
          'dialog',
          'layer'
        ],
        'done',
      ]);
    });
  }

  @override
  DebugPrintCallback get debugPrintOverride => _message;

  void _message(String? message, {int? wrapWidth}) {
    debugPrintSynchronously(message, wrapWidth: wrapWidth);
    if (message == 'ANX_PANEL_HIDE_IME') {
      _commands.add('hide');
      Timer.run(() => _request(false));
    } else if (message == 'ANX_PANEL_TYPE_IME') {
      _commands.add('type');
      // This binding is only used for offline replays. The emulator script
      // sends KEYCODE_X through Android instead.
      Timer.run(() {
        final value = _editing!;
        final updated = value.replaced(value.selection, disconnect ? 'x' : 'X');
        _send(SystemChannels.textInput, 'TextInputClient.updateEditingState',
            [_client!, updated.toJSON()]);
      });
    } else if (message == 'ANX_PANEL_CLOSE_SHEET') {
      _commands.add('close');
      Timer.run(handlePopRoute);
    } else if (message != null && message.startsWith('ANX_BACK_SWIPE ')) {
      _commands.add(message.split(' ').last);
      Timer.run(handlePopRoute);
    } else if (message == 'ANX_PANEL_IME_DONE') {
      _commands.add('done');
    }
  }

  void _send(MethodChannel channel, String method, Object value) {
    unawaited(defaultBinaryMessenger.handlePlatformMessage(channel.name,
        channel.codec.encodeMethodCall(MethodCall(method, value)), null));
  }

  void _request(bool visible) {
    if (_requested == visible) return;
    _requested = visible;
    final view = platformDispatcher.views.single;
    final start = view.viewInsets.bottom;
    final revision = ++_revision;
    if (visible) {
      _opens++;
    } else {
      _hides++;
      if (start > 0 && start < 883) _interrupted.add(start);
    }

    // The failing API 36 run delivered the first reversal at 663/883
    // and the Back reversal at 38/883 physical pixels.
    final first = switch (_opens) { 2 => 663.0, 3 => 38.0, _ => 132.0 };
    // Android may still report a fully open IME after accepting the hide
    // request. Replay both that sequence and an immediate reversal.
    final finish = finishOpening && !visible && start > 0 && start < 883;
    if (finish) {
      Timer(const Duration(milliseconds: 2), () {
        if (revision != _revision) return;
        view.viewInsets = const FakeViewPadding(bottom: 883);
        _send(ReaderKeyboard.channel, 'end', true);
      });
    }
    Timer(Duration(milliseconds: lateBounds ? 17 : 5), () {
      if (revision == _revision) _send(ReaderKeyboard.channel, 'start', 883);
    });
    final heights = visible
        ? [first, 720.0, 883.0]
        : finish
            ? [94.0, 32.0, 0.0]
            : [start / 2, start / 4, 0.0];
    for (final (index, height) in heights.indexed) {
      Timer(Duration(milliseconds: 12 + index * 36), () {
        if (revision != _revision) return;
        view.viewInsets = FakeViewPadding(bottom: height.roundToDouble());
        if (index != heights.length - 1) return;
        _send(ReaderKeyboard.channel, 'end', visible);
        if (!visible && disconnect && _client != null) {
          _send(SystemChannels.textInput, 'TextInputClient.onConnectionClosed',
              [_client]);
          _editing = null;
          _client = null;
        }
      });
    }
  }
}

void main() {
  final binding = _ImeBinding();
  for (final late in [false, true]) {
    for (final finish in [false, true]) {
      for (final disconnect in [false, true]) {
        group(
            'Android callbacks outside pump, late bounds=$late, finish opening=$finish, disconnect=$disconnect',
            () {
          setUp(() {
            binding.lateBounds = late;
            binding.finishOpening = finish;
            binding.disconnect = disconnect;
          });
          registerReaderMotionTest();
        });
      }
    }
  }
}
