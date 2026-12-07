import 'dart:async';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/reading_time.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:flutter/foundation.dart';

/// Pending PDF reading-progress update stored at app level by `book.id`.
///
/// Crucially:
/// 1. The shared [book] object is NEVER mutated before SQLite confirms write.
/// 2. Persistence updates ONLY reading-progress columns (`last_read_position`,
///    `reading_percentage`, `update_time`) while verifying book identity
///    (`id`, `is_deleted = 0`, `file_path`, optional `file_md5`), so a delayed
///    cross-page retry can NEVER clobber newer title/cover/group edits!
class PendingPdfProgress {
  PendingPdfProgress({
    required this.book,
    required this.pageNumber,
    required this.lastReadPosition,
    required this.readingPercentage,
    required this.updateTime,
    this.onCommitted,
  })  : bookId = book.id,
        expectedFilePath = book.filePath,
        expectedMd5 = book.md5;

  final Book book;
  final int bookId;
  final String expectedFilePath;
  final String? expectedMd5;
  final int pageNumber;
  final String lastReadPosition;
  final double readingPercentage;
  final DateTime updateTime;
  final VoidCallback? onCommitted;
}

class PendingPdfReadingTime {
  const PendingPdfReadingTime({
    required this.bookId,
    required this.readingSeconds,
    this.startedAt,
  });

  final int bookId;
  final int readingSeconds;
  final DateTime? startedAt;
}

class PdfActiveSessionSnapshot {
  const PdfActiveSessionSnapshot({
    this.progress,
    this.readingTime,
  });

  final PendingPdfProgress? progress;
  final PendingPdfReadingTime? readingTime;
}

class PdfFlushResult {
  const PdfFlushResult({
    required this.allSucceeded,
    required this.wroteAnyData,
  });

  final bool allSucceeded;
  final bool wroteAnyData;
}

typedef PdfSessionSnapshotCollector = PdfActiveSessionSnapshot Function();
typedef PdfUpdateReadingProgressFn = Future<bool> Function({
  required int bookId,
  required String lastReadPosition,
  required double readingPercentage,
  required DateTime updateTime,
  required String expectedFilePath,
  String? expectedMd5,
});
typedef PdfInsertReadingTimeFn = Future<void> Function(
  int bookId,
  int readingSeconds,
  DateTime? startedAt,
);

/// App-level persistence coordinator for PDF reading sessions.
///
/// Guarantees:
/// 1. Single serialized persistence queue shared across debounced saves,
///    app-background transitions, page exits, and pre-sync flushes.
/// 2. Targeted partial-column SQLite updates (`BookDao.updateReadingProgress`)
///    preserve concurrent metadata changes (cover, title, group) across retries.
/// 3. Shared `Book` objects are mutated ONLY after SQLite confirms the update.
/// 4. Tracks a monotonic [committedLocalRevision] vs [lastUploadedLocalRevision]
///    so WebDAV sync knows whether local PDF progress still needs uploading
///    even when timestamps are within 5 seconds of a prior upload.
class PdfPersistenceCoordinator {
  PdfPersistenceCoordinator({
    PdfUpdateReadingProgressFn? updateReadingProgress,
    PdfInsertReadingTimeFn? insertReadingTime,
    this.retryDelay = const Duration(milliseconds: 250),
  })  : _updateReadingProgress = updateReadingProgress ??
            (({
              required int bookId,
              required String lastReadPosition,
              required double readingPercentage,
              required DateTime updateTime,
              required String expectedFilePath,
              String? expectedMd5,
            }) =>
                bookDao.updateReadingProgress(
                  bookId: bookId,
                  lastReadPosition: lastReadPosition,
                  readingPercentage: readingPercentage,
                  updateTime: updateTime,
                  expectedFilePath: expectedFilePath,
                  expectedMd5: expectedMd5,
                )),
        _insertReadingTime = insertReadingTime ??
            ((bookId, seconds, startedAt) => readingTimeDao.insertReadingTime(
                  ReadingTime(bookId: bookId, readingTime: seconds),
                  startedAt: startedAt,
                ));

  static final PdfPersistenceCoordinator instance = PdfPersistenceCoordinator();

  final PdfUpdateReadingProgressFn _updateReadingProgress;
  final PdfInsertReadingTimeFn _insertReadingTime;
  final Duration retryDelay;

  final Map<int, PendingPdfProgress> _pendingProgressByBookId = {};
  final Map<int, int> _progressRevisionByBookId = {};
  final Map<int, PendingPdfReadingTime> _pendingReadingTimeByBookId = {};

  Object? _activeSessionToken;
  PdfSessionSnapshotCollector? _activeSessionCollector;
  Future<void> _serialChain = Future<void>.value();

  int _committedLocalRevision = 0;
  int _lastUploadedLocalRevision = 0;

  int get committedLocalRevision => _committedLocalRevision;
  int get lastUploadedLocalRevision => _lastUploadedLocalRevision;

  /// True when at least one local PDF progress/reading-time commit has not yet
  /// been included in a confirmed WebDAV DB upload (or superseded by a DB
  /// download).
  bool get hasUnuploadedLocalCommit =>
      _committedLocalRevision > _lastUploadedLocalRevision;

  bool get hasPendingWrites =>
      _pendingProgressByBookId.isNotEmpty ||
      _pendingReadingTimeByBookId.isNotEmpty;

  PendingPdfProgress? pendingProgressForBook(int bookId) =>
      _pendingProgressByBookId[bookId];

  PendingPdfReadingTime? pendingReadingTimeForBook(int bookId) =>
      _pendingReadingTimeByBookId[bookId];

  /// Marks that a DB snapshot captured at [uploadedRevision] has been
  /// successfully uploaded to WebDAV.
  void markLocalCommitUploaded(int uploadedRevision) {
    if (uploadedRevision > _lastUploadedLocalRevision) {
      _lastUploadedLocalRevision = uploadedRevision;
    }
  }

  /// Marks that a remote DB download has atomically replaced the local DB,
  /// superseding any local commits recorded at or before [supersededRevision]
  /// and dropping stale pre-download progress retries.
  void markRemoteDatabaseApplied(int supersededRevision) {
    if (supersededRevision > _lastUploadedLocalRevision) {
      _lastUploadedLocalRevision = supersededRevision;
    }
    _pendingProgressByBookId.clear();
  }

  @visibleForTesting
  void resetForTesting() {
    _pendingProgressByBookId.clear();
    _progressRevisionByBookId.clear();
    _pendingReadingTimeByBookId.clear();
    _activeSessionToken = null;
    _activeSessionCollector = null;
    _serialChain = Future<void>.value();
    _committedLocalRevision = 0;
    _lastUploadedLocalRevision = 0;
  }

  void registerActiveSession(
    Object token,
    PdfSessionSnapshotCollector collector,
  ) {
    _activeSessionToken = token;
    _activeSessionCollector = collector;
  }

  void unregisterActiveSession(Object token) {
    if (identical(_activeSessionToken, token)) {
      _activeSessionToken = null;
      _activeSessionCollector = null;
    }
  }

  /// Records a pending progress update keyed by `entry.bookId` without
  /// mutating [entry.book].
  void recordPendingProgress(PendingPdfProgress entry) {
    final bookId = entry.bookId;
    _pendingProgressByBookId[bookId] = entry;
    _progressRevisionByBookId[bookId] =
        (_progressRevisionByBookId[bookId] ?? 0) + 1;
  }

  /// Accumulates pending reading time keyed by `entry.bookId`.
  void recordPendingReadingTime(PendingPdfReadingTime entry) {
    if (entry.readingSeconds <= 0) return;
    final existing = _pendingReadingTimeByBookId[entry.bookId];
    if (existing == null) {
      _pendingReadingTimeByBookId[entry.bookId] = entry;
    } else {
      _pendingReadingTimeByBookId[entry.bookId] = PendingPdfReadingTime(
        bookId: entry.bookId,
        readingSeconds: existing.readingSeconds + entry.readingSeconds,
        startedAt: existing.startedAt ?? entry.startedAt,
      );
    }
  }

  /// Synchronously pulls the latest dirty snapshot (if any) from the currently
  /// active PDF reader session into the app-level pending maps.
  void captureActiveSessionSnapshot() {
    final collector = _activeSessionCollector;
    if (collector == null) return;
    final snapshot = collector();
    if (snapshot.progress != null) {
      recordPendingProgress(snapshot.progress!);
    }
    if (snapshot.readingTime != null &&
        snapshot.readingTime!.readingSeconds > 0) {
      recordPendingReadingTime(snapshot.readingTime!);
    }
  }

  /// Serializes and flushes all pending PDF reading time and progress entries
  /// to SQLite.
  Future<PdfFlushResult> flushAll({int maxAttemptsPerItem = 2}) {
    captureActiveSessionSnapshot();

    final completer = Completer<PdfFlushResult>();
    final next = _serialChain.then((_) async {
      try {
        final result = await _drainPendingOnce(
          maxAttemptsPerItem: maxAttemptsPerItem,
        );
        completer.complete(result);
      } catch (e, s) {
        AnxLog.warning('PdfPersistenceCoordinator: flushAll error: $e', s);
        completer.complete(
          const PdfFlushResult(allSucceeded: false, wroteAnyData: false),
        );
      }
    });
    _serialChain = next.catchError((Object _) {});
    return completer.future;
  }

  /// Hook invoked by `Sync().syncData` BEFORE reading/uploading the SQLite DB.
  ///
  /// Returns `true` if all pending PDF writes succeeded (or none were pending),
  /// or `false` if any local PDF DB write failed so auto-sync should pause
  /// instead of uploading a stale DB snapshot.
  Future<bool> flushBeforeSync() async {
    final result = await flushAll(maxAttemptsPerItem: 2);
    return result.allSucceeded;
  }

  Future<PdfFlushResult> _drainPendingOnce({
    required int maxAttemptsPerItem,
  }) async {
    captureActiveSessionSnapshot();

    bool allSucceeded = true;
    bool wroteAnyData = false;

    // 1. Flush pending reading time entries.
    final rtBookIds = _pendingReadingTimeByBookId.keys.toList();
    for (final bookId in rtBookIds) {
      final entry = _pendingReadingTimeByBookId[bookId];
      if (entry == null || entry.readingSeconds <= 0) {
        _pendingReadingTimeByBookId.remove(bookId);
        continue;
      }

      bool committed = false;
      for (int attempt = 1; attempt <= maxAttemptsPerItem; attempt++) {
        try {
          await _insertReadingTime(
            entry.bookId,
            entry.readingSeconds,
            entry.startedAt,
          );
          committed = true;
          wroteAnyData = true;
          _committedLocalRevision++;
          break;
        } catch (e, s) {
          AnxLog.warning(
            'PdfPersistenceCoordinator: readingTime save attempt $attempt failed for book=$bookId: $e',
            s,
          );
          if (attempt < maxAttemptsPerItem && retryDelay > Duration.zero) {
            await Future<void>.delayed(retryDelay);
          }
        }
      }

      if (committed) {
        final latest = _pendingReadingTimeByBookId[bookId];
        if (latest != null) {
          final remaining = latest.readingSeconds - entry.readingSeconds;
          if (remaining <= 0) {
            _pendingReadingTimeByBookId.remove(bookId);
          } else {
            _pendingReadingTimeByBookId[bookId] = PendingPdfReadingTime(
              bookId: bookId,
              readingSeconds: remaining,
              startedAt: latest.startedAt,
            );
          }
        }
      } else {
        allSucceeded = false;
      }
    }

    // 2. Flush pending progress entries via partial-column identity-checked UPDATE.
    final progressBookIds = _pendingProgressByBookId.keys.toList();
    for (final bookId in progressBookIds) {
      while (_pendingProgressByBookId.containsKey(bookId)) {
        final entry = _pendingProgressByBookId[bookId]!;
        final rev = _progressRevisionByBookId[bookId] ?? 0;

        bool? updatedRow;
        for (int attempt = 1; attempt <= maxAttemptsPerItem; attempt++) {
          try {
            updatedRow = await _updateReadingProgress(
              bookId: entry.bookId,
              lastReadPosition: entry.lastReadPosition,
              readingPercentage: entry.readingPercentage,
              updateTime: entry.updateTime,
              expectedFilePath: entry.expectedFilePath,
              expectedMd5: entry.expectedMd5,
            );
            break;
          } catch (e, s) {
            AnxLog.warning(
              'PdfPersistenceCoordinator: progress save attempt $attempt failed for book=$bookId: $e',
              s,
            );
            if (attempt < maxAttemptsPerItem && retryDelay > Duration.zero) {
              await Future<void>.delayed(retryDelay);
            }
          }
        }

        if (updatedRow == true) {
          wroteAnyData = true;
          _committedLocalRevision++;
          // Mutate ONLY progress fields on shared Book AFTER SQLite confirmed.
          entry.book.lastReadPosition = entry.lastReadPosition;
          entry.book.readingPercentage = entry.readingPercentage;
          entry.book.updateTime = entry.updateTime;
          try {
            entry.onCommitted?.call();
          } catch (_) {}

          if ((_progressRevisionByBookId[bookId] ?? 0) == rev) {
            _pendingProgressByBookId.remove(bookId);
            break;
          }
        } else if (updatedRow == false) {
          // Matching row no longer exists (deleted or replaced) -> drop safely.
          AnxLog.info(
            'PdfPersistenceCoordinator: skipped stale progress retry for book=$bookId (row deleted or replaced)',
          );
          if ((_progressRevisionByBookId[bookId] ?? 0) == rev) {
            _pendingProgressByBookId.remove(bookId);
          }
          break;
        } else {
          // DB write threw -> retain pending progress at app level; do NOT mutate Book.
          allSucceeded = false;
          break;
        }
      }
    }

    return PdfFlushResult(
      allSucceeded: allSucceeded,
      wroteAnyData: wroteAnyData,
    );
  }
}

/// Direction-preserving sync queue that NEVER rewrites a manual sync's explicit
/// direction when auto-sync requests arrive concurrently.
class QueuedSyncRequest {
  const QueuedSyncRequest({
    required this.direction,
    required this.trigger,
    required this.enqueuedAtRevision,
  });

  final SyncDirection direction;
  final SyncTrigger trigger;
  final int enqueuedAtRevision;
}

class SyncRequestQueue {
  final List<QueuedSyncRequest> _queue = [];

  bool get isEmpty => _queue.isEmpty;
  bool get isNotEmpty => _queue.isNotEmpty;
  int get length => _queue.length;
  List<QueuedSyncRequest> get items => List.unmodifiable(_queue);

  /// Enqueues a sync request while another sync or standalone file transfer is
  /// active:
  /// - Manual requests ALWAYS retain their exact [direction] and are scheduled
  ///   ahead of deferred auto requests (never merged into `both`!).
  /// - Opposite directions stay separate queue entries.
  /// - Identical `(direction, trigger)` requests deduplicate while refreshing
  ///   [enqueuedAtRevision].
  void enqueue(
    SyncDirection direction,
    SyncTrigger trigger, {
    int enqueuedAtRevision = 0,
  }) {
    final existingIdx = _queue.indexWhere(
      (r) => r.trigger == trigger && r.direction == direction,
    );
    if (existingIdx >= 0) {
      final prev = _queue[existingIdx];
      _queue[existingIdx] = QueuedSyncRequest(
        direction: direction,
        trigger: trigger,
        enqueuedAtRevision: enqueuedAtRevision > prev.enqueuedAtRevision
            ? enqueuedAtRevision
            : prev.enqueuedAtRevision,
      );
      return;
    }

    final entry = QueuedSyncRequest(
      direction: direction,
      trigger: trigger,
      enqueuedAtRevision: enqueuedAtRevision,
    );
    if (trigger == SyncTrigger.manual) {
      final firstAutoIdx =
          _queue.indexWhere((r) => r.trigger != SyncTrigger.manual);
      if (firstAutoIdx < 0) {
        _queue.add(entry);
      } else {
        _queue.insert(firstAutoIdx, entry);
      }
    } else {
      _queue.add(entry);
    }
  }

  QueuedSyncRequest? takeNext() {
    if (_queue.isEmpty) return null;
    return _queue.removeAt(0);
  }

  /// Drops pre-download auto upload/both requests whose revisions were
  /// superseded by a completed remote DB download (while keeping any newer
  /// auto request enqueued at a higher revision, and keeping manual requests).
  void discardSupersededAutoRequests(int supersededRevision) {
    _queue.removeWhere(
      (r) =>
          r.trigger == SyncTrigger.auto &&
          r.enqueuedAtRevision <= supersededRevision,
    );
  }

  void clear() => _queue.clear();
}
