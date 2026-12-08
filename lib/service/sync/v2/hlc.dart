import 'dart:math';

/// Hybrid Logical Clock (HLC) timestamp.
///
/// Combines physical wall-clock milliseconds with a monotonic logical counter
/// and deterministic node tie-breaker so multi-device merges are strictly
/// ordered even when device clocks drift or jump backwards.
class HlcTimestamp implements Comparable<HlcTimestamp> {
  const HlcTimestamp({
    required this.wallTimeMs,
    required this.counter,
    required this.nodeId,
  });

  static const HlcTimestamp zero = HlcTimestamp(
    wallTimeMs: 0,
    counter: 0,
    nodeId: '',
  );

  final int wallTimeMs;
  final int counter;
  final String nodeId;

  bool get isZero => wallTimeMs == 0 && counter == 0 && nodeId.isEmpty;

  String encode() {
    final msPart = wallTimeMs.clamp(0, 9999999999999).toString().padLeft(15, '0');
    final counterPart =
        counter.clamp(0, 0xFFFF).toRadixString(16).padLeft(4, '0');
    return '$msPart-$counterPart-$nodeId';
  }

  static HlcTimestamp parse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return zero;
    final trimmed = raw.trim();
    final firstDash = trimmed.indexOf('-');
    if (firstDash <= 0) return zero;
    final secondDash = trimmed.indexOf('-', firstDash + 1);
    if (secondDash <= firstDash + 1) return zero;

    final ms = int.tryParse(trimmed.substring(0, firstDash)) ?? 0;
    final cnt =
        int.tryParse(trimmed.substring(firstDash + 1, secondDash), radix: 16) ??
            0;
    final node = trimmed.substring(secondDash + 1);
    return HlcTimestamp(wallTimeMs: ms, counter: cnt, nodeId: node);
  }

  @override
  int compareTo(HlcTimestamp other) {
    final msCmp = wallTimeMs.compareTo(other.wallTimeMs);
    if (msCmp != 0) return msCmp;
    final cntCmp = counter.compareTo(other.counter);
    if (cntCmp != 0) return cntCmp;
    return nodeId.compareTo(other.nodeId);
  }

  bool operator >(HlcTimestamp other) => compareTo(other) > 0;
  bool operator >=(HlcTimestamp other) => compareTo(other) >= 0;
  bool operator <(HlcTimestamp other) => compareTo(other) < 0;
  bool operator <=(HlcTimestamp other) => compareTo(other) <= 0;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HlcTimestamp &&
          wallTimeMs == other.wallTimeMs &&
          counter == other.counter &&
          nodeId == other.nodeId;

  @override
  int get hashCode => Object.hash(wallTimeMs, counter, nodeId);

  @override
  String toString() => encode();
}

/// Mutable HLC generator bound to a local device node ID.
class HlcClock {
  HlcClock({
    required this.nodeId,
    HlcTimestamp? initial,
    int Function()? nowMs,
  })  : _last = initial ?? HlcTimestamp.zero,
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final String nodeId;
  final int Function() _nowMs;
  HlcTimestamp _last;

  HlcTimestamp get current => _last;

  /// Generates a strictly greater timestamp for a new local mutation.
  HlcTimestamp tick() {
    final physical = _nowMs();
    if (physical > _last.wallTimeMs) {
      _last = HlcTimestamp(
        wallTimeMs: physical,
        counter: 0,
        nodeId: nodeId,
      );
    } else {
      _last = HlcTimestamp(
        wallTimeMs: _last.wallTimeMs,
        counter: _last.counter + 1,
        nodeId: nodeId,
      );
    }
    return _last;
  }

  /// Advances local clock upon observing a remote timestamp so future local
  /// mutations causally dominate the observed remote state.
  HlcTimestamp observe(HlcTimestamp remote) {
    if (remote.isZero) return _last;
    final physical = _nowMs();
    final maxWall = max(physical, max(_last.wallTimeMs, remote.wallTimeMs));

    int nextCounter;
    if (maxWall == _last.wallTimeMs && maxWall == remote.wallTimeMs) {
      nextCounter = max(_last.counter, remote.counter) + 1;
    } else if (maxWall == _last.wallTimeMs) {
      nextCounter = _last.counter + 1;
    } else if (maxWall == remote.wallTimeMs) {
      nextCounter = remote.counter + 1;
    } else {
      nextCounter = 0;
    }

    _last = HlcTimestamp(
      wallTimeMs: maxWall,
      counter: nextCounter,
      nodeId: nodeId,
    );
    return _last;
  }

  /// Creates a timestamp anchored to an existing historical wall-clock time
  /// (used when bootstrapping legacy rows into Sync v2 for the first time).
  HlcTimestamp seedFromDateTime(DateTime? dt) {
    final ms = dt?.millisecondsSinceEpoch ?? _nowMs();
    final seeded = HlcTimestamp(
      wallTimeMs: ms > 0 ? ms : 1,
      counter: 0,
      nodeId: nodeId,
    );
    if (seeded > _last) {
      _last = seeded;
    }
    return seeded;
  }
}
