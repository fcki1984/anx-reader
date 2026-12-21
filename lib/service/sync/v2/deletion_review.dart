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
  static const _keptMirror = 'review_kept_mirror_notes';

  // A failed upload leaves the same rows absent from the mirror. Suppress
  // only those already kept by the reader, and only for that exact file.
  static Future<Set<String>> keptMirrorNotes(
      SyncMetaStore store, String mirrorHash) async {
    final raw = await store.getKv(_keptMirror);
    if (raw == null) return const {};
    final saved = jsonDecode(raw);
    return saved['sha'] == mirrorHash
        ? Set<String>.from(saved['notes'])
        : const {};
  }

  static Future<void> mirrorPublished(SyncMetaStore store) =>
      store.setKv(_keptMirror, null);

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

  static Future<void> check(SyncMetaStore store, RawSqliteSnapshot before,
      DeviceStateSnapshot local, SyncV2MergeOutcome merged, HlcClock clock,
      {String? mirrorHash,
      Iterable<SyncNoteRecord> externalNotes = const [],
      Map<String, String> writerNames = const {}}) async {
    // Bridge timestamps are synthesized again on every pull. Bind those
    // decisions to the downloaded file instead of the transient clock.
    String revision(HlcTimestamp time) =>
        time.nodeId == externalBridgeDeviceId && mirrorHash != null
            ? mirrorHash
            : time.encode();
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
    // Missing mirror rows are inferred deletions, even if a saved projection
    // supplies their revision history. Count only this pull, never earlier
    // deletions relayed by peers. Bookmarks have no revision history.
    final missing = {
      for (final n in externalNotes)
        if (n.isDeleted) n.noteKey: n.deleteHlc
    };
    final notes = merged.notes.values.where((n) {
      if (!before.notes.containsKey(n.noteKey)) return false;
      if (keys.contains(n.bookKey)) return true;
      if (!n.isDeleted) return false;
      if (missing.length > 1 && missing[n.noteKey] == n.deleteHlc) return true;
      return n.tracksText && (n.versions?.seen.isEmpty ?? true);
    }).toList()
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
    if (keep && mirrorHash != null && missing.isNotEmpty) {
      final kept = [
        for (final n in notes)
          if (missing[n.noteKey] == n.deleteHlc) n.noteKey
      ];
      if (kept.isNotEmpty) {
        await store.setKv(
            _keptMirror, jsonEncode({'sha': mirrorHash, 'notes': kept}));
      }
    }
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
  }
}
