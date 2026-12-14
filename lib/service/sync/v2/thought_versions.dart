import 'dart:convert';

import 'package:anx_reader/service/sync/v2/hlc.dart';

/// Multi-value register for a single private thought. Null is a deletion.
/// A device may supersede only the revisions it actually saw. Keep at most
/// one clock per former writer, without retaining superseded text.
class ThoughtVersions {
  ThoughtVersions._(this.heads, this.seen);
  final Map<HlcTimestamp, String?> heads;
  final Map<String, HlcTimestamp> seen;

  factory ThoughtVersions.initial(HlcTimestamp stamp, String? text) =>
      ThoughtVersions._({stamp: text}, {});

  bool get pending => heads.values.toSet().length > 1;
  bool get deleted => heads.values.every((v) => v == null);
  List<HlcTimestamp> get ordered =>
      heads.keys.toList()..sort((a, b) => b.compareTo(a));
  HlcTimestamp get primary =>
      ordered.firstWhere((s) => heads[s] != null, orElse: () => ordered.first);
  String? get visible => heads[primary];
  String? get conflict => pending ? jsonEncode(toJson()) : null;

  static void _observe(Map<String, HlcTimestamp> seen, HlcTimestamp stamp) {
    final old = seen[stamp.nodeId];
    if (old == null || stamp > old) seen[stamp.nodeId] = stamp;
  }

  ThoughtVersions write(HlcTimestamp stamp, String? value) {
    final past = Map.of(seen);
    for (final head in heads.keys) {
      _observe(past, head);
    }
    return ThoughtVersions._({stamp: value}, past);
  }

  ThoughtVersions merge(ThoughtVersions other) {
    final past = Map.of(seen);
    for (final stamp in other.seen.values) {
      _observe(past, stamp);
    }
    final active = <HlcTimestamp, String?>{};
    for (final source in [heads, other.heads]) {
      for (final entry in source.entries) {
        final stamp = entry.key;
        final removed = past[stamp.nodeId];
        if (removed != null && removed >= stamp) continue;
        // A pre-upgrade peer can relay the same timestamp without the new
        // fields. Give identical dots a stable value independent of order.
        if (!active.containsKey(stamp) ||
            (entry.value ?? '').compareTo(active[stamp] ?? '') > 0) {
          active[stamp] = entry.value;
        }
      }
    }
    if (active.isEmpty) {
      throw const FormatException('Inconsistent thought history');
    }
    return ThoughtVersions._(active, past);
  }

  Map<String, dynamic> toJson() => {
        'heads': {for (final stamp in ordered) stamp.encode(): heads[stamp]},
        'seen': (seen.values.toList()..sort()).map((s) => s.encode()).toList(),
      };

  factory ThoughtVersions.fromJson(Map json) {
    final heads = <HlcTimestamp, String?>{};
    final seen = <String, HlcTimestamp>{};
    for (final entry in (json['heads'] as Map).entries) {
      final stamp = HlcTimestamp.parse(entry.key as String);
      if (stamp.isZero) throw const FormatException('Missing thought revision');
      heads[stamp] = entry.value as String?;
    }
    for (final raw in json['seen'] as List) {
      _observe(seen, HlcTimestamp.parse(raw as String));
    }
    if (heads.isEmpty) throw const FormatException('Missing thought versions');
    return ThoughtVersions._(heads, seen);
  }
}
