import 'dart:convert';

import 'package:anx_reader/models/note_excerpts.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';

/// Multi-value register for a single private thought. Null is a deletion.
/// A device may supersede only the revisions it actually saw. Keep at most
/// one clock per former writer, without retaining superseded text.
class ThoughtVersions {
  ThoughtVersions._(this.heads, this.seen,
      [this._unversioned = const {}, this.sources = const {}]);

  // Keep the 2.0.10 text-only heads intact. Sources belong to a revision,
  // not to the device which supplied its colour or attached reference.
  final Map<HlcTimestamp, String> sources;
  String? get visibleSources => sources[primary];
  (String?, String?) identity(HlcTimestamp stamp) =>
      (heads[stamp], sources[stamp]);

  Map<String, dynamic> get sourceMap => {
        for (final stamp in ordered)
          if (sources.containsKey(stamp))
            stamp.encode(): jsonDecode(sources[stamp]!),
      };

  // A legacy peer can concatenate two notes without changing the winning
  // revision. Keep track of such unverified copies through intermediate merges.
  final Set<HlcTimestamp> _unversioned;
  final Map<HlcTimestamp, String?> heads;
  final Map<String, HlcTimestamp> seen;

  factory ThoughtVersions.initial(HlcTimestamp stamp, String? text) =>
      ThoughtVersions._({stamp: text}, {});

  factory ThoughtVersions.unversioned(HlcTimestamp stamp, String? text) =>
      ThoughtVersions._({stamp: text}, {}, {stamp});

  bool get pending =>
      heads.length > 1 && heads.keys.map(identity).toSet().length > 1;

  ThoughtVersions withSources(String? raw) {
    final valid = NoteExcerpts.validated(visible, raw);
    if (valid == null) return this;
    return ThoughtVersions._(
        heads, seen, _unversioned, {...sources, primary: valid});
  }

  // Resolve only when every concurrent writer appended to the same base.
  // Persist the joined text in a real head so an older peer sees all of it.
  ThoughtVersions combineAppends(HlcClock clock) {
    if (!pending || heads.length != sources.length) return this;
    final merged = NoteExcerpts.merge([
      for (final s in ordered) (text: heads[s]!, sourcesJson: sources[s]!),
    ]);
    if (merged == null) return this;
    clock.observe(ordered.first);
    return write(clock.tick(), merged.text, sourcesJson: merged.sourcesJson);
  }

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

  ThoughtVersions write(HlcTimestamp stamp, String? value,
      {String? sourcesJson}) {
    final past = Map.of(seen);
    for (final head in heads.keys) {
      _observe(past, head);
    }
    return ThoughtVersions._({stamp: value}, past).withSources(sourcesJson);
  }

  ThoughtVersions merge(ThoughtVersions other) {
    final past = Map.of(seen);
    for (final stamp in other.seen.values) {
      _observe(past, stamp);
    }
    final active = <HlcTimestamp, String?>{};
    final unversioned = <HlcTimestamp>{};
    for (final source in [this, other]) {
      for (final entry in source.heads.entries) {
        final stamp = entry.key;
        final removed = past[stamp.nodeId];
        if (removed != null && removed >= stamp) continue;
        final fallback = source._unversioned.contains(stamp);
        if (active.containsKey(stamp)) {
          // Only break ties for the very same revision. Distinct offline
          // writes, including deletions, still require normal conflict review.
          if (fallback != unversioned.contains(stamp)) {
            if (fallback) continue;
          } else if ((entry.value ?? '').compareTo(active[stamp] ?? '') <= 0) {
            continue;
          }
        }
        active[stamp] = entry.value;
        if (fallback) {
          unversioned.add(stamp);
        } else {
          unversioned.remove(stamp);
        }
      }
    }
    if (active.isEmpty) {
      throw const FormatException('Inconsistent thought history');
    }
    if (sources.isEmpty && other.sources.isEmpty) {
      return ThoughtVersions._(active, past, unversioned);
    }
    final retained = <HlcTimestamp, String>{};
    for (final stamp in active.keys) {
      // A 2.0.10 relay omits the optional map. Only restore information
      // belonging to this exact revision, and never attach it to edited text.
      final matches = {
        for (final version in [this, other])
          if (active[stamp] == version.heads[stamp] &&
              version.sources[stamp] != null)
            version.sources[stamp]!,
      };
      if (matches.length == 1) retained[stamp] = matches.single;
    }
    return ThoughtVersions._(active, past, unversioned, retained);
  }

  Map<String, dynamic> toJson({bool includeSources = true}) => {
        if (includeSources && sources.isNotEmpty) 'excerptSources': sourceMap,
        'heads': {for (final stamp in ordered) stamp.encode(): heads[stamp]},
        if (_unversioned.isNotEmpty)
          'unversioned': [
            for (final s in ordered)
              if (_unversioned.contains(s)) s.encode()
          ],
        'seen': (seen.values.toList()..sort()).map((s) => s.encode()).toList(),
      };

  factory ThoughtVersions.fromJson(Map json, {Object? excerptSources}) {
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
    final unversioned = <HlcTimestamp>{
      for (final raw in json['unversioned'] as List? ?? const [])
        HlcTimestamp.parse(raw as String),
    };
    final raw = excerptSources ?? json['excerptSources'];
    final sources = <HlcTimestamp, String>{};
    if (raw is Map) {
      for (final entry in heads.entries) {
        final data = raw[entry.key.encode()];
        if (data is! List) continue;
        final valid = NoteExcerpts.validated(entry.value, jsonEncode(data));
        if (valid != null) sources[entry.key] = valid;
      }
    }
    return ThoughtVersions._(
        heads, seen, unversioned.intersection(heads.keys.toSet()), sources);
  }
}
