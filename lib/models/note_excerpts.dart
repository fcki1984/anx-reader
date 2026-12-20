import 'dart:convert';

import 'package:crypto/crypto.dart';

typedef ExcerptNote = ({String text, String sourcesJson});

String _digest(String text) => sha256.convert(utf8.encode(text)).toString();

/// The enclosing annotation supplies the book edition and CFI. Offsets are
/// Dart string indices into this exact revision, never local SQLite row IDs.
class _Source {
  const _Source(
      this.id, this.hash, this.start, this.end, this.digest, this.base);

  final String id, hash, digest;
  final int start, end;

  // Only a verified append can be merged automatically. Hand edits invalidate
  // its old prefix but may leave a perfectly good link to the original post.
  final String? base;

  String get key => '$id/$hash';

  Map<String, Object> toJson() => {
        'id': id,
        'hash': hash,
        'start': start,
        'end': end,
        'digest': digest,
        if (base != null) 'base': base!,
      };

  _Source moved(int offset) =>
      _Source(id, hash, offset, offset + end - start, digest, null);
}

/// Provenance lives beside the note. Exports and older apps still see only
/// the normal "[author] text" paragraphs.
abstract final class NoteExcerpts {
  static List<_Source> _read(String? raw, [String? text]) {
    if (raw == null || raw.isEmpty) return [];
    final Object? list;
    try {
      list = jsonDecode(raw);
    } on FormatException {
      return [];
    }
    if (list is! List) return [];
    final result = <_Source>[];
    for (final item in list) {
      if (item
          case {
            'id': String id,
            'hash': String hash,
            'start': int start,
            'end': int end,
            'digest': String digest,
          }) {
        if (id.isEmpty ||
            start < 0 ||
            end <= start ||
            hash.length != 64 ||
            digest.length != 64 ||
            (text != null && end > text.length)) {
          return [];
        }
        final base = item['base'];
        result.add(_Source(id, hash, start, end, digest,
            base is String && base.length == 64 ? base : null));
      } else {
        return [];
      }
    }
    result.sort((a, b) => a.start.compareTo(b.start));
    var last = 0;
    final seen = <String>{};
    for (final entry in result) {
      if (!seen.add(entry.key) ||
          entry.start < last ||
          text != null &&
              _digest(text.substring(entry.start, entry.end)) != entry.digest) {
        return [];
      }
      last = entry.end;
    }
    return result;
  }

  static String? _encode(List<_Source> sources) =>
      sources.isEmpty ? null : jsonEncode(sources);

  static String? validated(String? text, String? raw) =>
      text == null ? null : _encode(_read(raw, text));

  static bool contains(String? sourcesJson, String postId, String body) {
    final hash = _digest(body);
    return _read(sourcesJson).any((e) => e.id == postId && e.hash == hash);
  }

  static ExcerptNote append(String prior, String? sourcesJson,
      {required String postId, required String body, required String label}) {
    if (postId.isEmpty || body.trim().isEmpty) {
      throw ArgumentError('Empty excerpt');
    }
    final entries = _read(sourcesJson, prior);
    final hash = _digest(body);
    if (entries.any((e) => e.id == postId && e.hash == hash)) {
      return (text: prior, sourcesJson: jsonEncode(entries));
    }
    final segment = '[$label] $body';
    final prefix = prior.isEmpty ? '' : '$prior\n\n';
    final text = '$prefix$segment';
    entries.add(_Source(postId, hash, prefix.length, text.length,
        _digest(segment), _digest(prior)));
    return (text: text, sourcesJson: jsonEncode(entries));
  }

  /// Legacy labels were localized before saving. Only consider complete
  /// paragraphs outside already identified excerpts.
  static bool legacyMatch(String text, String body,
      {required bool ai, String? sourcesJson}) {
    // A once-legacy note may already contain new, unambiguous excerpts.
    // Mask those first so their visible text cannot be assigned a second ID.
    for (final entry in _read(sourcesJson, text).reversed) {
      text = text.replaceRange(entry.start, entry.end, '\uFFFC');
    }
    String normalize(String s) => s.replaceAll(r'\n\n', '\n\n');
    final normalized = '\n\n${normalize(text)}\n\n';
    final labels =
        ai ? const ['AI 回复', 'AI 回覆', 'AI reply'] : const ['我', 'Me'];
    final target = normalize(body);
    var matches = 0;
    for (final label in labels) {
      final match = '\n\n[$label] $target\n\n';
      final first = normalized.indexOf(match);
      if (first < 0) continue;
      if (++matches > 1 || normalized.lastIndexOf(match) != first) return false;
    }
    return matches == 1;
  }

  static List<Match> _blocks(String segment, String text) => segment
      .allMatches(text)
      .where((m) =>
          (m.start == 0 || text[m.start - 1] == '\n') &&
          (m.end == text.length || text[m.end] == '\n'))
      .toList();

  /// An edit above an excerpt moves its range. A changed or ambiguously
  /// duplicated block must not be associated with an unrelated post.
  static String? reanchor(String? old, String? raw, String? edited) {
    if (raw == null || old == null || edited == null || edited.isEmpty) {
      return null;
    }
    if (old == edited) return validated(old, raw);
    final entries = _read(raw, old);
    final next = <_Source>[];
    final groups = <String, List<_Source>>{};
    for (final entry in entries) {
      groups.putIfAbsent(entry.digest, () => []).add(entry);
    }
    for (final group in groups.values) {
      final segment = old.substring(group.first.start, group.first.end);
      final matches = _blocks(segment, edited);
      if (matches.length != group.length ||
          _blocks(segment, old).length != group.length) {
        continue;
      }
      for (var i = 0; i < matches.length; i++) {
        next.add(group[i].moved(matches[i].start));
      }
    }
    return validated(edited, _encode(next));
  }

  /// Only merge append-only revisions with byte-for-byte identical bases.
  /// Walk back through verified appended suffixes, retaining any common
  /// handwritten text and existing excerpts. Never infer identity from text.
  static ExcerptNote? merge(List<ExcerptNote> revisions) {
    if (revisions.length < 2) return null;
    final sources = <List<_Source>>[];
    final parts = <String, (_Source, String)>{};
    String? base;
    String? baseSources;
    for (final revision in revisions) {
      var text = revision.text;
      final entries = _read(revision.sourcesJson, text);
      if (entries.isEmpty) return null;
      final suffix = <_Source>[];
      while (entries.isNotEmpty) {
        final e = entries.last;
        if (e.end != text.length || e.base == null) break;
        if (e.start > 0 &&
            (e.start < 2 || text.substring(e.start - 2, e.start) != '\n\n')) {
          break;
        }
        final prior = e.start == 0 ? '' : text.substring(0, e.start - 2);
        if (_digest(prior) != e.base) break;
        final segment = text.substring(e.start);
        final known = parts[e.key];
        if (known == null || segment.compareTo(known.$2) < 0) {
          parts[e.key] = (e, segment);
        }
        suffix.add(entries.removeLast());
        text = prior;
      }
      if (suffix.isEmpty ||
          base != null && (base != text || baseSources != _encode(entries))) {
        return null;
      }
      base = text;
      baseSources = _encode(entries);
      sources.add(suffix.reversed.toList());
    }

    // Preserve the shared prefix in its original order, then order concurrent
    // additions identically on every peer, including a late third device.
    final keys = <String>[];
    for (final e in sources.first) {
      if (!sources.every(
          (s) => s.length > keys.length && s[keys.length].key == e.key)) {
        break;
      }
      keys.add(e.key);
    }
    final common = keys.toSet();
    keys.addAll(
        parts.keys.where((key) => !common.contains(key)).toList()..sort());
    var text = base!;
    final entries = _read(baseSources, text);
    for (final key in keys) {
      final (entry, segment) = parts[key]!;
      final start = text.isEmpty ? 0 : text.length + 2;
      entries.add(_Source(entry.id, entry.hash, start, start + segment.length,
          entry.digest, _digest(text)));
      text = text.isEmpty ? segment : '$text\n\n$segment';
    }
    return (text: text, sourcesJson: jsonEncode(entries));
  }
}
