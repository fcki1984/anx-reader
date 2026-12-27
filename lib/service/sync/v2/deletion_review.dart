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
  const DeletionReview(this.digest, this.books, this.notes, this.titles,
      {this.sources = const []});

  final String digest;
  final int books;
  final int notes;
  final List<String> titles;
  final List<String> sources;
  static const _pending = 'review_deletions';
  static const _decision = 'review_deletions_decision';
  static Future<DeletionReview?> load(SyncMetaStore store) async {
    final raw = await store.getKv(_pending);
    if (raw == null) return null;
    final data = jsonDecode(raw);
    return DeletionReview(data['digest'], data['books'], data['notes'],
        List<String>.from(data['titles']),
        sources: List<String>.from(data['sources'] ?? const []));
  }

  Future<void> choose(SyncMetaStore store, {required bool keep}) async {
    if ((await load(store))?.digest != digest) {
      throw const DeletionReviewRequired();
    }
    await store.setKv(_decision, jsonEncode({'digest': digest, 'keep': keep}));
  }

  static Future<void> clear(SyncMetaStore store) async {
    if (await store.getKv(_pending) == null) return;
    await store.setKv(_decision, null);
    await store.setKv(_pending, null);
  }

  /// A non-null result identifies a completed decision. Carry the original
  /// deletion versions to the cloud so a later edit cannot reuse consent.
  static Future<Map<String, HlcTimestamp>?> check(
      SyncMetaStore store,
      RawSqliteSnapshot before,
      DeviceStateSnapshot local,
      SyncV2MergeOutcome merged,
      HlcClock clock,
      {Map<String, String> writerNames = const {}}) async {
    final books = merged.books.values
        .where((b) =>
            b.isDeleted &&
            // Neither title nor filename alone can identify an edition. Ask even if the
            // legacy peer explicitly deleted its own identically named book.
            (!b.explicitDelete ||
                b.bookKey.startsWith('title:') ||
                b.bookKey.startsWith('path:')) &&
            before.books[b.bookKey]?.isDeleted == false)
        .toList()
      ..sort((a, b) => a.bookKey.compareTo(b.bookKey));
    final keys = books.map((e) => e.bookKey).toSet();
    final notes = merged.notes.values.where((n) {
      if (!before.notes.containsKey(n.noteKey)) return false;
      if (keys.contains(n.bookKey)) return true;
      if (!n.isDeleted) return false;
      return n.tracksText && (n.versions?.seen.isEmpty ?? true);
    }).toList()
      ..sort((a, b) => a.noteKey.compareTo(b.noteKey));
    if (books.isEmpty && notes.isEmpty) {
      await clear(store);
      return null;
    }
    final digest = sha256
        .convert(utf8.encode(jsonEncode([
          for (final b in books)
            [
              b.bookKey,
              b.deleteHlc.encode(),
              before.books[b.bookKey]!.toJson()
            ],
          for (final n in notes)
            [
              n.noteKey,
              n.deleteHlc.encode(),
              before.notes[n.noteKey]!.toJson(),
              before.notes[n.noteKey]!.conflict,
              if (n.versions != null)
                for (final stamp in n.history.ordered)
                  [stamp.encode(), n.history.heads[stamp]]
            ],
        ])))
        .toString();
    final response = jsonDecode(await store.getKv(_decision) ?? '{}');
    if (response['digest'] != digest) {
      final writers = {
        for (final b in books) b.deleteHlc.nodeId,
        for (final n in notes)
          if (n.isDeleted) n.deleteHlc.nodeId,
      }..remove('');
      await store.setKv(_decision, null);
      await store.setKv(
          _pending,
          jsonEncode({
            'digest': digest,
            'books': books.length,
            'notes': notes.length,
            'sources': [for (final id in writers) writerNames[id] ?? id],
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
          isDeleted: !keep,
          explicitDelete: !keep,
          // A legacy or external deletion approved here begins its local
          // recovery window once. Never reset a modern peer's timestamp.
          deletedAtMs: b.deletedAtMs ?? DateTime.now().millisecondsSinceEpoch,
          deleteHlc: clock.tick());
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
    return {for (final book in books) book.bookKey: book.deleteHlc};
  }
}
