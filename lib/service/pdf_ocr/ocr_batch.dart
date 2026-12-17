import 'dart:ui';

import 'package:flutter/foundation.dart';

/// PDF pages are always one-based, independent of printed page labels.
List<int>? parseOcrPages(String input, int totalPages) {
  final pages = <int>{};
  for (final item in input.replaceAll('，', ',').split(',')) {
    final match =
        RegExp(r'^(\d+)(?:\s*[-–—]\s*(\d+))?$').firstMatch(item.trim());
    if (match == null) return null;
    final start = int.tryParse(match[1]!);
    final end = int.tryParse(match[2] ?? match[1]!);
    if (start == null ||
        end == null ||
        start < 1 ||
        start > end ||
        end > totalPages) {
      return null;
    }
    for (var i = start; i <= end; i++) {
      pages.add(i);
    }
  }
  return pages.toList()..sort();
}

String formatOcrPages(List<int> pages) {
  final ranges = <String>[];
  for (var i = 0; i < pages.length; i++) {
    final start = pages[i];
    while (i + 1 < pages.length && pages[i + 1] == pages[i] + 1) {
      i++;
    }
    ranges.add(start == pages[i] ? '$start' : '$start–${pages[i]}');
  }
  return ranges.join(', ');
}

/// Only page numbers and engine choice are persisted. Restoring never starts
/// work, so a remote batch requires fresh confirmation even after a crash.
class OcrBatch extends ChangeNotifier {
  OcrBatch(this.totalPages, this.saveJob);

  final int totalPages;
  final Future<void> Function(Map<String, dynamic>?) saveJob;
  int total = 0;
  bool remote = false;
  bool vision = false;
  Rect? area;
  bool running = false;
  bool pausing = false;
  bool _closed = false;
  bool get closed => _closed;
  List<int> _queue = [];
  int _next = 0;
  final List<int> failed = [];
  int get completed => total - (_queue.length - _next) - failed.length;
  bool get pending => total > completed;
  List<int> get remaining => [...failed, ..._queue.skip(_next)]..sort();

  void restore(Map<String, dynamic>? job) {
    if (job == null) return;
    final pages = parseOcrPages(job['pages']?.toString() ?? '', totalPages);
    final count = job['total'];
    if (pages == null ||
        count is! int ||
        count > totalPages ||
        count < pages.length ||
        job['remote'] is! bool) {
      return;
    }
    if (job.containsKey('area')) {
      if (job['area'] case [num l, num t, num r, num b]) {
        final box = Rect.fromLTRB(
            l.toDouble(), t.toDouble(), r.toDouble(), b.toDouble());
        if (!box.isFinite ||
            box.isEmpty ||
            l < 0 ||
            t < 0 ||
            r > 1 ||
            b > 1 ||
            count != 1) {
          return;
        }
        area = box;
      } else {
        return;
      }
    }
    vision = job['vision'] == true;
    remote = job['remote'] as bool;
    total = count;
    final errors = parseOcrPages(job['failed']?.toString() ?? '', totalPages);
    final errorSet = errors?.toSet() ?? {};
    failed.addAll(pages.where(errorSet.contains));
    _queue = pages.where((p) => !errorSet.contains(p)).toList();
  }

  Future<void> _checkpoint() => saveJob(pending
      ? {
          'remote': remote,
          if (vision) 'vision': true,
          if (area case final rect?)
            'area': [rect.left, rect.top, rect.right, rect.bottom],
          'pages': formatOcrPages(remaining),
          'failed': formatOcrPages(failed),
          'total': total,
        }
      : null);

  void pause() {
    if (!running || _closed) return;
    pausing = true;
    notifyListeners();
  }

  Future<void> discard() async {
    if (running || _closed) return;
    await saveJob(null);
    if (_closed) return;
    total = _next = 0;
    failed.clear();
    _queue.clear();
    notifyListeners();
  }

  Future<void> run({
    required List<int> pages,
    required bool useRemote,
    bool useVision = false,
    Rect? region,
    required Future<void> Function(int page, bool replace) process,
    Future<void> Function()? prepare,
  }) async {
    if (running || _closed || pages.isEmpty) return;
    if (region != null &&
        (pages.length != 1 ||
            !region.isFinite ||
            region.isEmpty ||
            region.intersect(const Rect.fromLTWH(0, 0, 1, 1)) != region)) {
      throw ArgumentError.value(region);
    }
    if (pending &&
        (useVision != vision ||
            region != area ||
            useRemote != remote ||
            !listEquals(remaining, pages))) {
      throw StateError('Finish or discard the pending OCR job first.');
    }
    if (!pending) total = pages.length;
    remote = useRemote;
    vision = useVision;
    area = region;
    _queue = List.of(pages);
    failed.clear();
    _next = 0;
    running = true;
    notifyListeners();
    try {
      await _checkpoint();
      if (!_closed && !pausing) await prepare?.call();
      while (!_closed && !pausing && _next < _queue.length) {
        final page = _queue[_next];
        try {
          await process(page, total == 1);
        } catch (_) {
          failed.add(page);
        }
        if (_closed) return;
        _next++;
        await _checkpoint();
        if (!_closed) notifyListeners();
      }
    } finally {
      running = pausing = false;
      if (!_closed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _closed = true;
    super.dispose();
  }
}
