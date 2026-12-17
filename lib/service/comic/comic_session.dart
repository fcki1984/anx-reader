import 'dart:async';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:flutter/widgets.dart';

/// CBZ and PDF have the same database and pre-sync durability requirements.
/// Reuse the serialized write queue, but never encode a comic as a PDF page.
class ComicSession with WidgetsBindingObserver {
  ComicSession(this.book, {PdfPersistenceCoordinator? persistence})
      : queue = persistence ?? PdfPersistenceCoordinator.instance {
    final pending = queue.pendingProgressForBook(book.id);
    initial = ComicProgress.parse(pending?.expectedFilePath == book.filePath
        ? pending!.lastReadPosition
        : book.lastReadPosition);
    queue.registerActiveSession(this, _snapshot);
    WidgetsBinding.instance.addObserver(this);
  }

  final Book book;
  final PdfPersistenceCoordinator queue;
  late final ComicProgress initial;
  final _watch = Stopwatch();
  DateTime? _startedAt;
  ComicProgress? _pending;
  Timer? _timer;
  bool _closed = false;
  bool _active = true;
  bool _read = false;
  bool _hasChanges = false;
  late String _lastPosition = initial.encode();

  void onProgress(int page, int total, double fraction) {
    if (_closed || page < 1 || total < page || !fraction.isFinite) return;
    _read = true;
    if (_active && !_watch.isRunning) {
      _watch.start();
      _startedAt ??= DateTime.now();
    }
    final point = ComicProgress(page: page, total: total, fraction: fraction);
    final position = point.encode();
    // Image load and mode changes can report the same synced position.
    if (position == _lastPosition) return;
    _lastPosition = position;
    _pending = point;
    _timer?.cancel();
    _timer = Timer(
        const Duration(milliseconds: 600), () => unawaited(queue.flushAll()));
  }

  PdfActiveSessionSnapshot _snapshot() {
    final point = _pending;
    _pending = null;
    PendingPdfReadingTime? time;
    final seconds = _watch.elapsed.inSeconds;
    if (seconds >= 5) {
      time = PendingPdfReadingTime(
          bookId: book.id, readingSeconds: seconds, startedAt: _startedAt);
      _watch.reset();
      _startedAt = _watch.isRunning ? DateTime.now() : null;
    }
    if (point != null || time != null) _hasChanges = true;
    return PdfActiveSessionSnapshot(
        progress: point == null
            ? null
            : PendingPdfProgress(
                book: book,
                pageNumber: point.page,
                lastReadPosition: point.encode(),
                readingPercentage: point.percentage,
                updateTime: DateTime.now()),
        readingTime: time);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _active = state == AppLifecycleState.resumed;
    if (_active) {
      if (_read) {
        _watch.start();
        _startedAt ??= DateTime.now();
      }
    } else {
      _watch.stop();
      _timer?.cancel();
      unawaited(queue.flushAll());
    }
  }

  Future<bool> finish() async {
    if (_closed) return false;
    _closed = true;
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _watch.stop();
    queue.captureActiveSessionSnapshot();
    queue.unregisterActiveSession(this);
    final flushed = await queue.flushAll();
    return _hasChanges && flushed.allSucceeded;
  }
}
