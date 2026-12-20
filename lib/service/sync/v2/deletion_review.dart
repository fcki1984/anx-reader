import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'hlc.dart';
import 'sqlite_snapshot_codec.dart';
import 'sync_meta_store.dart';
import 'sync_v2_merger.dart';
import 'sync_v2_models.dart';

class DeletionReviewRequired implements Exception {
  const DeletionReviewRequired();
}

/// A legacy client could interpret a read failure as removal of every row.
/// Decisions are local and only valid for the exact rows the reader saw.
class DeletionReview {
  const DeletionReview(this.digest, this.books, this.notes, this.titles);

  final String digest;
  final int books;
  final int notes;
  final List<String> titles;
  static const _pending = 'review_deletions';
  static const _decision = 'review_deletions_decision';

  static Future<DeletionReview?> load(SyncMetaStore store) async {
    final raw = await store.getKv(_pending);
    if (raw == null) return null;
    final data = jsonDecode(raw);
    return DeletionReview(data['digest'], data['books'], data['notes'],
        List<String>.from(data['titles']));
  }

  Future<void> choose(SyncMetaStore store, {required bool keep}) async {
    if ((await load(store))?.digest != digest)
      throw const DeletionReviewRequired();
    await store.setKv(_decision, jsonEncode({'digest': digest, 'keep': keep}));
  }

  static Future<void> clear(SyncMetaStore store) async {
    if (await store.getKv(_pending) == null) return;
    await store.setKv(_decision, null);
    await store.setKv(_pending, null);
  }

  static Future<void> check(SyncMetaStore store, RawSqliteSnapshot before,
      DeviceStateSnapshot local, SyncV2MergeOutcome merged, HlcClock clock,
      {String? mirrorHash}) async {
    // Bridge timestamps are synthesized again on every pull. Bind those
    // decisions to the downloaded file instead of the transient clock.
    String revision(HlcTimestamp time) =>
        time.nodeId == externalBridgeDeviceId && mirrorHash != null
            ? mirrorHash
            : time.encode();
    final books = merged.books.values
        .where((b) =>
            b.isDeleted &&
            !b.explicitDelete &&
            before.books[b.bookKey]?.isDeleted == false)
        .toList()
      ..sort((a, b) => a.bookKey.compareTo(b.bookKey));
    final keys = books.map((e) => e.bookKey).toSet();
    final notes = merged.notes.values
        .where((n) =>
            before.notes.containsKey(n.noteKey) &&
            (keys.contains(n.bookKey) ||
                (n.isDeleted &&
                    n.tracksText &&
                    (n.versions?.seen.isEmpty ?? true))))
        .toList()
      ..sort((a, b) => a.noteKey.compareTo(b.noteKey));
    if (books.isEmpty && notes.isEmpty) {
      await clear(store);
      return;
    }
    final digest = sha256
        .convert(utf8.encode(jsonEncode([
          for (final b in books)
            [
              b.bookKey,
              revision(b.deleteHlc),
              before.books[b.bookKey]!.toJson()
            ],
          for (final n in notes)
            [
              n.noteKey,
              revision(n.deleteHlc),
              before.notes[n.noteKey]!.toJson(),
              before.notes[n.noteKey]!.conflict,
              if (n.versions != null)
                for (final stamp in n.history.ordered)
                  [revision(stamp), n.history.heads[stamp]]
            ],
        ])))
        .toString();
    final response = jsonDecode(await store.getKv(_decision) ?? '{}');
    if (response['digest'] != digest) {
      await store.setKv(_decision, null);
      await store.setKv(
          _pending,
          jsonEncode({
            'digest': digest,
            'books': books.length,
            'notes': notes.length,
            'titles': [
              for (final k in {...keys, ...notes.map((n) => n.bookKey)})
                before.books[k]?.title ?? ''
            ],
          }));
      throw const DeletionReviewRequired();
    }
    final keep = response['keep'] == true;
    for (final b in books) {
      clock.observe(b.deleteHlc);
      merged.books[b.bookKey] = b.copyWith(
          isDeleted: !keep, explicitDelete: !keep, deleteHlc: clock.tick());
    }
    for (final n in notes) {
      if (!n.isDeleted && !n.history.heads.containsValue(null)) continue;
      final original = local.notes[n.noteKey]!;
      clock.observe(n.maxHlc);
      if (!keep) {
        if (n.tracksText) {
          merged.notes[n.noteKey] = n.withHistory(
              n.history.merge(original.history).write(clock.tick(), null));
        }
        continue;
      }
      merged.notes[n.noteKey] = n.tracksText
          ? original.withHistory(n.history.merge(original.history).write(
              clock.tick(), original.readerNote ?? '',
              sourcesJson: original.excerptSourcesJson))
          : original.copyWith(deleteHlc: clock.tick());
    }
  }
}
