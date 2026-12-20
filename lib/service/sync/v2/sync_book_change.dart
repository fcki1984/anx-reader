import 'dart:convert';

import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:crypto/crypto.dart';

enum SyncBookUpdate { added, removed, metadata }

/// A local before/after comparison. A sync key can contain a filename, so
/// store only its digest. Resolve the current title at display time.
class SyncBookChange {
  const SyncBookChange({
    required this.digest,
    this.update,
    this.from,
    this.to,
    this.notes = 0,
    this.thoughtsAdded = 0,
    this.thoughtsUpdated = 0,
    this.thoughtsDeleted = 0,
    this.thoughtsPending = 0,
  });

  final String digest;
  final SyncBookUpdate? update;
  final double? from;
  final double? to;
  final int notes;
  final int thoughtsAdded;
  final int thoughtsUpdated;
  final int thoughtsDeleted;
  final int thoughtsPending;
  int get otherNotes =>
      notes -
      thoughtsAdded -
      thoughtsUpdated -
      thoughtsDeleted -
      thoughtsPending;

  static String digestOf(String bookKey) =>
      sha256.convert(utf8.encode(bookKey)).toString();

  static List<SyncBookChange> compare(
      RawSqliteSnapshot before, RawSqliteSnapshot after,
      {Set<String> localMoves = const {}}) {
    final notes = <String, int>{};
    final added = <String, int>{};
    final updated = <String, int>{};
    final deleted = <String, int>{};
    final pending = <String, int>{};
    for (final id in {...before.notes.keys, ...after.notes.keys}) {
      final old = before.notes[id];
      final next = after.notes[id];
      if (old != null &&
          next != null &&
          old.styleEquals(next) &&
          old.conflict == next.conflict &&
          old.excerptSourcesJson == next.excerptSourcesJson &&
          old.readerNoteEquals(next)) {
        continue;
      }
      final key = (next ?? old!).bookKey;
      notes[key] = (notes[key] ?? 0) + 1;
      if ((next ?? old!).type.startsWith(BookNote.thoughtPrefix)) {
        final counts = next == null
            ? deleted
            : next.conflict != null
                ? pending
                : old == null
                    ? added
                    : updated;
        counts[key] = (counts[key] ?? 0) + 1;
      }
    }
    final result = <SyncBookChange>[];
    for (final key in {
      ...before.books.keys,
      ...after.books.keys,
      ...notes.keys
    }) {
      final old = before.books[key];
      final next = after.books[key];
      final existed = old != null && !old.isDeleted;
      final exists = next != null && !next.isDeleted;
      SyncBookUpdate? update;
      if (existed != exists) {
        update = exists ? SyncBookUpdate.added : SyncBookUpdate.removed;
      } else if (existed && exists && !old.metaEquals(next)) {
        update = SyncBookUpdate.metadata;
      }
      final moved = exists &&
          !localMoves.contains(key) &&
          (existed
              ? !old.progressEquals(next)
              : next.readingPercentage > 0 || next.lastReadPosition.isNotEmpty);
      if (update == null && !moved && !notes.containsKey(key)) continue;
      result.add(SyncBookChange(
        digest: digestOf(key),
        update: update,
        from: moved && existed ? old.readingPercentage : null,
        to: moved ? next.readingPercentage : null,
        notes: notes[key] ?? 0,
        thoughtsAdded: added[key] ?? 0,
        thoughtsUpdated: updated[key] ?? 0,
        thoughtsDeleted: deleted[key] ?? 0,
        thoughtsPending: pending[key] ?? 0,
      ));
    }
    return result;
  }

  Map<String, dynamic> toJson() => {
        'digest': digest,
        if (update != null) 'update': update!.name,
        if (from != null) 'from': from,
        if (to != null) 'to': to,
        if (thoughtsAdded != 0) 'thoughtsAdded': thoughtsAdded,
        if (thoughtsUpdated != 0) 'thoughtsUpdated': thoughtsUpdated,
        if (thoughtsDeleted != 0) 'thoughtsDeleted': thoughtsDeleted,
        if (thoughtsPending != 0) 'thoughtsPending': thoughtsPending,
        if (notes != 0) 'notes': notes,
      };

  factory SyncBookChange.fromJson(Map json) => SyncBookChange(
        digest: json['digest'] as String,
        update: json['update'] == null
            ? null
            : SyncBookUpdate.values.byName(json['update']),
        from: (json['from'] as num?)?.toDouble(),
        to: (json['to'] as num?)?.toDouble(),
        thoughtsAdded: (json['thoughtsAdded'] as int?) ?? 0,
        thoughtsUpdated: (json['thoughtsUpdated'] as int?) ?? 0,
        thoughtsDeleted: (json['thoughtsDeleted'] as int?) ?? 0,
        thoughtsPending: (json['thoughtsPending'] as int?) ?? 0,
        notes: (json['notes'] as int?) ?? 0,
      );
}
