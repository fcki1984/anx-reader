import 'dart:math';

import 'hlc.dart';
import 'folder_order.dart';
import 'sync_models.dart';

/// Deterministic field-level record mergers shared by Anx Cloud Server and
/// Anx Reader clients. Preserves exact Sync v2 CRDT semantics.
abstract final class SyncRecordMerger {
  static SyncBookRecord mergeBook(SyncBookRecord a, SyncBookRecord b) {
    final metaWinner = b.metaHlc > a.metaHlc ? b : a;
    final metaLoser = identical(metaWinner, a) ? b : a;

    final progressWinner = b.progressHlc > a.progressHlc ? b : a;
    final deleteWinner = b.deleteHlc > a.deleteHlc ? b : a;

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
      lastReadAtIso:
          SyncBookRecord.latestReadAt(a.lastReadAtIso, b.lastReadAtIso),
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

  static SyncNoteRecord mergeNote(
    SyncNoteRecord a,
    SyncNoteRecord b, {
    HlcClock? combineClock,
  }) {
    final styleWinner = b.styleHlc > a.styleHlc ? b : a;
    final referenceWinner = b.referenceHlc > a.referenceHlc ? b : a;
    final deleteWinner = b.deleteHlc > a.deleteHlc ? b : a;

    if (a.tracksText && b.tracksText) {
      if (b.readerNoteHlc.isZero && b.deleteHlc.isZero) {
        return styleWinner
            .copyWith(referenceFrom: referenceWinner)
            .withHistory(a.history);
      }
      var history = a.history.merge(b.history);
      if (combineClock != null &&
          history.sources.isNotEmpty &&
          history.pending) {
        history = history.combineAppends(combineClock);
      }
      final updated = a.updateTimeIso.compareTo(b.updateTimeIso) >= 0
          ? a.updateTimeIso
          : b.updateTimeIso;
      return styleWinner
          .copyWith(updateTimeIso: updated, referenceFrom: referenceWinner)
          .withHistory(history);
    }

    return styleWinner.copyWith(
      isDeleted: deleteWinner.isDeleted,
      deleteHlc: deleteWinner.deleteHlc,
    );
  }

  static SyncGroupRecord mergeGroup(SyncGroupRecord a, SyncGroupRecord b) {
    final winner = b.hlc > a.hlc ? b : a;
    final other = identical(winner, a) ? b : a;
    // A name can be reused after deletion. Never resurrect its old settings.
    if (winner.differentCreation(other.createTimeIso) ||
        (!winner.isDeleted && other.isDeleted)) {
      return winner;
    }
    return winner.copyWith(
      shelf: winner.shelf ?? other.shelf,
      manualOrder: winner.manualOrder ?? other.manualOrder,
      shelfOrders: FolderOrder.merge(a.shelfOrders, b.shelfOrders),
    );
  }

  static SyncTagRecord mergeTag(SyncTagRecord a, SyncTagRecord b) =>
      b.hlc > a.hlc ? b : a;

  static SyncBookTagRecord mergeBookTag(
    SyncBookTagRecord a,
    SyncBookTagRecord b,
  ) =>
      b.hlc > a.hlc ? b : a;

  static SyncThemeRecord mergeTheme(SyncThemeRecord a, SyncThemeRecord b) =>
      b.hlc > a.hlc ? b : a;

  /// Computes net reading seconds per `bookKey|date` cell from monotonic
  /// per-device gross counters and cleared-prefix watermarks.
  static Map<String, int> computeReadingTotals({
    required Map<String, Map<String, int>> countersByDevice,
    Map<String, Map<String, int>> clearedByWriter = const {},
  }) {
    final totals = <String, int>{};
    for (final devMap in countersByDevice.values) {
      for (final cell in devMap.entries) {
        if (cell.value <= 0) continue;
        totals[cell.key] = (totals[cell.key] ?? 0) + cell.value;
      }
    }
    for (final writer in clearedByWriter.entries) {
      for (final cell in writer.value.entries) {
        final gross = countersByDevice[writer.key]?[cell.key] ?? 0;
        if (gross <= 0 || cell.value <= 0) continue;
        final current = totals[cell.key] ?? 0;
        final next = current - min<int>(gross, cell.value);
        totals[cell.key] = next > 0 ? next : 0;
      }
    }
    return totals;
  }
}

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
  final Map<String, Map<String, int>> readingTimeByDevice;
  final Map<String, Map<String, int>> readingTimeCleared;
  final Map<String, int> mergedReadingTotals;
  final List<ProgressJumpNotice> progressNotices;
  final bool localDbChanged;
  final int booksUpdatedCount;
  final int notesUpdatedCount;
  final int readingTimeCellsUpdated;
}

/// Full multi-device snapshot merger (used by VPS `anx/sync_v2/` importer and
/// compatible with existing Sync v2 snapshot semantics).
class SyncV2Merger {
  static Map<String, String> writerNames(
          Iterable<DeviceStateSnapshot> states) =>
      {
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

    final progressWinnerDevice = <String, String>{};
    final originalLocalBooks = localState.books;
    final names = writerNames([localState, ...remoteStates]);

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

    final orderedRemotes = List<DeviceStateSnapshot>.from(remoteStates)
      ..sort((a, b) => a.deviceId.compareTo(b.deviceId));

    for (final remote in orderedRemotes) {
      if (remote.deviceId == localDeviceId) continue;

      for (final entry in remote.groups.entries) {
        final existing = groups[entry.key];
        groups[entry.key] = existing == null
            ? entry.value
            : SyncRecordMerger.mergeGroup(existing, entry.value);
      }

      for (final entry in remote.books.entries) {
        final key = entry.key;
        final inc = entry.value;
        final cur = books[key];
        if (cur == null) {
          books[key] = inc;
          booksUpdated++;
          continue;
        }
        final merged = SyncRecordMerger.mergeBook(cur, inc);
        if (!merged.contentEquals(cur)) {
          booksUpdated++;
        }
        if (inc.progressHlc > cur.progressHlc) {
          final writer = inc.progressHlc.nodeId;
          progressWinnerDevice[key] =
              names[writer] ?? (writer.isEmpty ? remote.deviceId : writer);
        }
        books[key] = merged;
      }

      for (final entry in remote.notes.entries) {
        final key = entry.key;
        final inc = entry.value;
        touchedNotes.add(key);
        final cur = notes[key];
        notes[key] = cur == null ? inc : SyncRecordMerger.mergeNote(cur, inc);
      }

      for (final entry in remote.tags.entries) {
        final cur = tags[entry.key];
        tags[entry.key] = cur == null
            ? entry.value
            : SyncRecordMerger.mergeTag(cur, entry.value);
      }

      for (final entry in remote.bookTags.entries) {
        final cur = bookTags[entry.key];
        bookTags[entry.key] = cur == null
            ? entry.value
            : SyncRecordMerger.mergeBookTag(cur, entry.value);
      }

      for (final entry in remote.themes.entries) {
        final cur = themes[entry.key];
        themes[entry.key] = cur == null
            ? entry.value
            : SyncRecordMerger.mergeTheme(cur, entry.value);
      }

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

    final mergedTotals = <String, int>{};
    for (final devMap in countersByDevice.values) {
      for (final cell in devMap.entries) {
        if (cell.value <= 0) continue;
        mergedTotals[cell.key] = (mergedTotals[cell.key] ?? 0) + cell.value;
      }
    }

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
