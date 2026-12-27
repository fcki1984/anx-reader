import 'dart:async';
import 'dart:collection';

/// One rolling minute across generation tasks. Only the head of the queue
/// claims an available slot. A cancelled request never consumes one.
class AiRequestQueue {
  AiRequestQueue({
    required this.limit,
    required this.onWait,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final int Function() limit;
  final void Function(int seconds) onWait;
  final DateTime Function() _now;
  final _started = Queue<DateTime>();
  final _pending = Queue<({bool Function() current, Completer<bool> result})>();
  Timer? _timer;

  Future<bool> enter(bool Function() current) {
    final result = Completer<bool>();
    _pending.add((current: current, result: result));
    _advance();
    return result.future;
  }

  void _advance() {
    _timer?.cancel();
    final now = _now();
    const window = Duration(minutes: 1);
    final rpm = limit();
    while (_started.isNotEmpty &&
        (rpm <= 0 || now.difference(_started.first) >= window)) {
      _started.removeFirst();
    }
    _pending.removeWhere((request) {
      try {
        if (request.current()) return false;
        request.result.complete(false);
      } catch (error, stack) {
        request.result.completeError(error, stack);
      }
      return true;
    });
    while (_pending.isNotEmpty && (rpm <= 0 || _started.length < rpm)) {
      if (rpm > 0) _started.add(now);
      _pending.removeFirst().result.complete(true);
    }
    if (_pending.isEmpty) {
      onWait(0);
      return;
    }
    // Reducing the limit can require more than one previously used slot
    // to expire before admitting even the first waiting request.
    final wait =
        _started.elementAt(_started.length - rpm).add(window).difference(now);
    onWait((wait.inMicroseconds / Duration.microsecondsPerSecond).ceil());
    const tick = Duration(seconds: 1);
    _timer = Timer(wait < tick ? wait : tick, _advance);
  }
}
