import 'dart:math';

import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';

class SyncV2MergeOutcome {
  const SyncV2MergeOutcome({
    required this.books,
    required this.notes,
    required this.groups,
    required this.tags,
    required this.bookTags,
    required this.themes,
    required this.readingTimeByDevice,
    this.readingTimeCleared = const {},
    required this.mergedReadingTotals,
    required this.progressNotices,
    required this.localDbChanged,
    required this.booksUpdatedCount,
    required this.notesUpdatedCount,
    required this.readingTimeCellsUpdated,
  });

  final Map<String, SyncBookRecord> books;
  final Map<String, SyncNoteRecord> notes;
  final Map<String, SyncGroupRecord> groups;
  final Map<String, SyncTagRecord> tags;
  final Map<String, SyncBookTagRecord> bookTags;
  final Map<String, SyncThemeRecord> themes;

  /// `Map<deviceId, Map<'bookKey|date', seconds>>`
  final Map<String, Map<String, int>> readingTimeByDevice;

  final Map<String, Map<String, int>> readingTimeCleared;

  /// Final summed reading seconds per `'bookKey|date'` to write into `tb_reading_time`.
  final Map<String, int> mergedReadingTotals;

  /// Non-blocking undo notices for books where another device superseded a
  /// distinct non-empty local position.
  final List<ProgressJumpNotice> progressNotices;

  final bool localDbChanged;
  final int booksUpdatedCount;
  final int notesUpdatedCount;
  final int readingTimeCellsUpdated;
}

/// Pure, deterministic CRDT-lite / field-level HLC merger for Sync v2.
class SyncV2Merger {
  static Map<String, String> writerNames(
          Iterable<DeviceStateSnapshot> states) =>
      {
        externalBridgeDeviceId: 'anx-calibre-manager',
        for (final state in states)
          state.deviceId:
              state.deviceName.isEmpty ? state.deviceId : state.deviceName,
      };

  static SyncV2MergeOutcome merge({
    required String localDeviceId,
    HlcClock? clock,
    required DeviceStateSnapshot localState,
    required Map<String, Map<String, int>> knownReadingCountersByDevice,
    required List<DeviceStateSnapshot> remoteStates,
    Map<String, int> currentAppliedReadingTotals = const {},
    Map<String, int> restoredReadingTotals = const {},
  }) {
    final books = Map<String, SyncBookRecord>.from(localState.books);
    final notes = Map<String, SyncNoteRecord>.from(localState.notes);
    final groups = Map<String, SyncGroupRecord>.from(localState.groups);
    final tags = Map<String, SyncTagRecord>.from(localState.tags);
    final bookTags = Map<String, SyncBookTagRecord>.from(localState.bookTags);
    final themes = Map<String, SyncThemeRecord>.from(localState.themes);

    // Track which remote device won a book's progress so we can show a friendly
    // undo notice if this device had a distinct local reading position.
    final progressWinnerDevice = <String, String>{};
    final originalLocalBooks = localState.books;
    final names = writerNames([localState, ...remoteStates]);

    // Deep-copy reading time counters per device.
    final countersByDevice = <String, Map<String, int>>{};
    for (final entry in knownReadingCountersByDevice.entries) {
      countersByDevice[entry.key] = Map<String, int>.from(entry.value);
    }
    countersByDevice[localDeviceId] =
        Map<String, int>.from(localState.ownReadingTime);

    final extCounter = countersByDevice.putIfAbsent(
      externalBridgeDeviceId,
      () => <String, int>{},
    );
    for (final e in localState.externalReadingTime.entries) {
      extCounter[e.key] = max(extCounter[e.key] ?? 0, e.value);
    }

    var booksUpdated = 0;
    final touchedNotes = <String>{};

    // Sort remote snapshots deterministically by deviceId so merge order never
    // affects the final state.
    final orderedRemotes = List<DeviceStateSnapshot>.from(remoteStates)
      ..sort((a, b) => a.deviceId.compareTo(b.deviceId));

    for (final remote in orderedRemotes) {
      if (remote.deviceId == localDeviceId) continue;

      // 1. Groups
      for (final entry in remote.groups.entries) {
        final existing = groups[entry.key];
        if (existing == null || entry.value.hlc > existing.hlc) {
          groups[entry.key] = entry.value.copyWith(
              manualOrder: entry.value.manualOrder ?? existing?.manualOrder);
        } else if (existing.manualOrder == null &&
            entry.value.manualOrder != null) {
          // A newer legacy device can rename a folder without knowing its order.
          groups[entry.key] =
              existing.copyWith(manualOrder: entry.value.manualOrder);
        }
      }

      // 2. Books (field-level merge: metadata / progress / delete tombstone)
      for (final entry in remote.books.entries) {
        final key = entry.key;
        final inc = entry.value;
        final cur = books[key];
        if (cur == null) {
          books[key] = inc;
          booksUpdated++;
          continue;
        }
        final merged = _mergeBook(cur, inc);
        if (!merged.contentEquals(cur)) {
          booksUpdated++;
        }
        if (inc.progressHlc > cur.progressHlc) {
          // A cached peer can relay another device's progress verbatim.
          final writer = inc.progressHlc.nodeId;
          progressWinnerDevice[key] =
              names[writer] ?? (writer.isEmpty ? remote.deviceId : writer);
        }
        books[key] = merged;
      }

      // 3. Notes (field-level merge: style/content vs readerNote vs tombstone)
      for (final entry in remote.notes.entries) {
        final key = entry.key;
        final inc = entry.value;
        touchedNotes.add(key);
        final cur = notes[key];
        if (cur == null) {
          notes[key] = inc;
          continue;
        }
        final merged = _mergeNote(cur, inc);
        notes[key] = merged;
      }

      // 4. Tags
      for (final entry in remote.tags.entries) {
        final cur = tags[entry.key];
        if (cur == null || entry.value.hlc > cur.hlc) {
          tags[entry.key] = entry.value;
        }
      }

      // 5. Book-Tag relations
      for (final entry in remote.bookTags.entries) {
        final cur = bookTags[entry.key];
        if (cur == null || entry.value.hlc > cur.hlc) {
          bookTags[entry.key] = entry.value;
        }
      }

      // 6. Themes
      for (final entry in remote.themes.entries) {
        final cur = themes[entry.key];
        if (cur == null || entry.value.hlc > cur.hlc) {
          themes[entry.key] = entry.value;
        }
      }

      // 7. Reading Time CRDT G-Counter per device
      final devCounters = countersByDevice.putIfAbsent(
        remote.deviceId,
        () => <String, int>{},
      );
      for (final cell in remote.ownReadingTime.entries) {
        devCounters[cell.key] = max(devCounters[cell.key] ?? 0, cell.value);
      }
      for (final cell in remote.externalReadingTime.entries) {
        extCounter[cell.key] = max(extCounter[cell.key] ?? 0, cell.value);
      }
    }

    // First collect *all* concurrent heads. Combining an intermediate pair
    // before seeing a third peer could discard its distinct edit.
    var notesUpdated = 0;
    for (final key in touchedNotes) {
      var current = notes[key]!;
      final history = current.versions;
      if (history != null && history.sources.isNotEmpty && history.pending) {
        final combined = history.combineAppends(clock ??= HlcClock(
            nodeId: localDeviceId,
            initial: localState.latestHlc,
            nowMs: () => 0));
        if (!identical(combined, history)) {
          current = notes[key] = current.withHistory(combined);
        }
      }
      if (localState.notes[key]?.contentEquals(current) != true) notesUpdated++;
    }

    // A clear covers only the prefix the deleting reader actually saw.
    // Keep gross counters monotonic so old clients can still contribute.
    final cleared = <String, Map<String, int>>{};
    for (final state in [localState, ...remoteStates]) {
      for (final writer in state.readingTimeCleared.entries) {
        final marks = cleared.putIfAbsent(writer.key, () => {});
        for (final cell in writer.value.entries) {
          if (cell.value <= 0) continue;
          marks[cell.key] = max(marks[cell.key] ?? 0, cell.value);
        }
      }
    }

    // Compute final summed reading totals across all devices.
    final mergedTotals = <String, int>{};
    for (final devMap in countersByDevice.values) {
      for (final cell in devMap.entries) {
        if (cell.value <= 0) continue;
        mergedTotals[cell.key] = (mergedTotals[cell.key] ?? 0) + cell.value;
      }
    }

    // A restore imports totals, not a new device contribution. Count only
    // seconds not already represented by the native and bridge counters.
    for (final entry in restoredReadingTotals.entries) {
      final missing = entry.value - (mergedTotals[entry.key] ?? 0);
      if (missing <= 0) continue;
      extCounter[entry.key] = (extCounter[entry.key] ?? 0) + missing;
      mergedTotals[entry.key] = entry.value;
    }

    for (final writer in cleared.entries) {
      for (final cell in writer.value.entries) {
        final gross = countersByDevice[writer.key]?[cell.key] ?? 0;
        if (gross <= 0) continue;
        mergedTotals[cell.key] =
            mergedTotals[cell.key]! - min(gross, cell.value);
      }
    }
    var readingTimeCellsUpdated = 0;
    for (final entry in mergedTotals.entries) {
      if ((currentAppliedReadingTotals[entry.key] ?? 0) != entry.value) {
        readingTimeCellsUpdated++;
      }
    }

    // Build non-blocking progress jump notices only when BOTH local and remote
    // had distinct non-empty positions on a non-deleted book and progress moved
    // meaningfully (or jumped backwards/differently).
    final notices = <ProgressJumpNotice>[];
    for (final entry in progressWinnerDevice.entries) {
      final bookKey = entry.key;
      final before = originalLocalBooks[bookKey];
      final after = books[bookKey];
      if (before == null || after == null || after.isDeleted) continue;
      if (before.lastReadPosition.isEmpty || after.lastReadPosition.isEmpty) {
        continue;
      }
      if (before.lastReadPosition == after.lastReadPosition) continue;
      notices.add(
        ProgressJumpNotice(
          bookKey: bookKey,
          bookTitle: after.title,
          previousPosition: before.lastReadPosition,
          previousPercentage: before.readingPercentage,
          syncedPosition: after.lastReadPosition,
          syncedPercentage: after.readingPercentage,
          sourceDeviceName: entry.value,
          recordedAtIso: DateTime.now().toIso8601String(),
        ),
      );
    }

    final localDbChanged = booksUpdated > 0 ||
        notesUpdated > 0 ||
        readingTimeCellsUpdated > 0 ||
        !_mapContentEquals(
            localState.groups, groups, (a, b) => a.contentEquals(b)) ||
        !_mapContentEquals(
            localState.tags, tags, (a, b) => a.contentEquals(b)) ||
        !_mapContentEquals(
            localState.bookTags, bookTags, (a, b) => a.contentEquals(b)) ||
        !_mapContentEquals(
            localState.themes, themes, (a, b) => a.contentEquals(b));

    return SyncV2MergeOutcome(
      books: books,
      notes: notes,
      groups: groups,
      tags: tags,
      bookTags: bookTags,
      themes: themes,
      readingTimeByDevice: countersByDevice,
      readingTimeCleared: cleared,
      mergedReadingTotals: mergedTotals,
      progressNotices: notices,
      localDbChanged: localDbChanged,
      booksUpdatedCount: booksUpdated,
      notesUpdatedCount: notesUpdated,
      readingTimeCellsUpdated: readingTimeCellsUpdated,
    );
  }

  static SyncBookRecord _mergeBook(SyncBookRecord a, SyncBookRecord b) {
    final metaWinner = b.metaHlc > a.metaHlc ? b : a;
    final metaLoser = identical(metaWinner, a) ? b : a;

    final progressWinner = b.progressHlc > a.progressHlc ? b : a;
    final deleteWinner = b.deleteHlc > a.deleteHlc ? b : a;

    // Preserve non-empty md5 / coverPath / filePath if winner is missing them.
    final resolvedMd5 =
        (metaWinner.fileMd5 != null && metaWinner.fileMd5!.isNotEmpty)
            ? metaWinner.fileMd5
            : metaLoser.fileMd5;
    final resolvedCover = metaWinner.coverPath.isNotEmpty
        ? metaWinner.coverPath
        : metaLoser.coverPath;
    final resolvedFile = metaWinner.filePath.isNotEmpty
        ? metaWinner.filePath
        : metaLoser.filePath;

    // Keep earlier createTime when both exist.
    final earliestCreate = a.createTimeIso.compareTo(b.createTimeIso) <= 0
        ? a.createTimeIso
        : b.createTimeIso;

    return SyncBookRecord(
      bookKey: a.bookKey,
      fileMd5: resolvedMd5,
      title: metaWinner.title,
      author: metaWinner.author,
      description: metaWinner.description,
      coverPath: resolvedCover,
      filePath: resolvedFile,
      rating: metaWinner.rating,
      groupKey: metaWinner.groupKey,
      createTimeIso: earliestCreate,
      metaHlc: metaWinner.metaHlc,
      lastReadPosition: progressWinner.lastReadPosition,
      readingPercentage: progressWinner.readingPercentage,
      progressUpdateTimeIso: progressWinner.progressUpdateTimeIso,
      progressHlc: progressWinner.progressHlc,
      isDeleted: deleteWinner.isDeleted,
      deleteHlc: deleteWinner.deleteHlc,
      explicitDelete: deleteWinner.explicitDelete,
      deletedAtMs: deleteWinner.deletedAtMs ??
          (deleteWinner.isDeleted && a.deleteHlc == b.deleteHlc
              ? a.deletedAtMs ?? b.deletedAtMs
              : null),
    );
  }

  static SyncNoteRecord _mergeNote(SyncNoteRecord a, SyncNoteRecord b) {
    final styleWinner = b.styleHlc > a.styleHlc ? b : a;
    final referenceWinner = b.referenceHlc > a.referenceHlc ? b : a;
    final deleteWinner = b.deleteHlc > a.deleteHlc ? b : a;

    if (a.tracksText && b.tracksText) {
      if (b.readerNoteHlc.isZero && b.deleteHlc.isZero) {
        return styleWinner
            .copyWith(referenceFrom: referenceWinner)
            .withHistory(a.history);
      }
      final history = a.history.merge(b.history);
      final updated = a.updateTimeIso.compareTo(b.updateTimeIso) >= 0
          ? a.updateTimeIso
          : b.updateTimeIso;
      return styleWinner
          .copyWith(updateTimeIso: updated, referenceFrom: referenceWinner)
          .withHistory(history);
    }

    // Bookmarks have no handwritten text.
    return styleWinner.copyWith(
        isDeleted: deleteWinner.isDeleted, deleteHlc: deleteWinner.deleteHlc);
  }

  static bool _mapContentEquals<T>(
    Map<String, T> a,
    Map<String, T> b,
    bool Function(T, T) equals,
  ) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      final other = b[entry.key];
      if (other == null || !equals(entry.value, other)) return false;
    }
    return true;
  }
}
