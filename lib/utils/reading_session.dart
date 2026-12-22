/// Reading time is recorded for a foreground session once it reaches five
/// whole seconds. Progress persistence is independent of this decision.
bool shouldRecordReadingSession(int elapsedSeconds) => elapsedSeconds >= 5;

/// Measures one foreground period. A page save is a checkpoint, not a new
/// visit. Once eligible, even a one-second tail before closing belongs to it.
class ForegroundReadingTime {
  ForegroundReadingTime({Stopwatch? clock}) : _clock = clock ?? Stopwatch();
  final Stopwatch _clock;
  DateTime? _start;
  int _reported = 0;

  void start({DateTime? at}) {
    if (_clock.isRunning) return;
    _start = at ?? DateTime.now();
    _clock.start();
  }

  ({DateTime start, int seconds})? take({bool finish = false}) {
    if (_start == null) return null;
    if (finish) _clock.stop();
    final elapsed = _clock.elapsed.inSeconds;
    final result = shouldRecordReadingSession(elapsed) && elapsed > _reported
        ? (
            start: _start!.add(Duration(seconds: _reported)),
            seconds: elapsed - _reported
          )
        : null;
    if (finish) {
      _clock.reset();
      _reported = 0;
      _start = null;
    } else if (result != null) {
      _reported = elapsed;
    }
    return result;
  }
}
