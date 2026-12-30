import 'dart:async';

import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:anx_reader/utils/reading_session.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

/// One foreground visit to a particular original. There is deliberately no
/// persistent queue. Only the latest displayed location can follow a receipt.
class OnlineReadingSession {
  OnlineReadingSession(this.connection, this.book, {required this.onChanged})
      : _epoch = connection.epoch,
        _base = book.record.progressHlc.encode(),
        _saved = (book.record.lastReadPosition, book.record.readingPercentage);

  final OnlineConnection connection;
  final CloudBookListEntry book;
  final VoidCallback onChanged;
  final int _epoch;
  final _clock = ForegroundReadingTime();
  late final _path = '/api/books/${Uri.encodeComponent(book.record.bookKey)}';
  String _base;
  (String, double) _saved;
  (String, double)? _next;
  Timer? _timer, _delay;
  Future<void>? _opening, _writing, _checkpoint, _closing;
  bool _changed = false;

  bool get _current => !_changed && connection.isCurrent(_epoch);
  bool get active => _current && _closing == null;

  void changed() {
    if (!_current) return;
    _changed = true;
    _timer?.cancel();
    _delay?.cancel();
    _next = null;
    onChanged();
  }

  /// Call only after a readable page is visible. A restore is an open event
  /// by itself, even when reflow would produce a different location.
  void displayed(
      {String? position, double? percentage, bool debounce = false}) {
    if (!active) return;
    if (_opening == null) {
      _clock.start();
      _opening = _send('POST', 'opened', {
        'readAt': DateTime.now().toUtc().toIso8601String(),
      });
      _timer = Timer.periodic(const Duration(seconds: 15), (timer) {
        if (!active) {
          timer.cancel();
          return;
        }
        _checkpoint ??= _tick().whenComplete(() => _checkpoint = null);
      });
    }
    if (position == null || percentage == null) return;
    _next = (position, percentage);
    _delay?.cancel();
    if (debounce) {
      _delay = Timer(const Duration(milliseconds: 250), _flush);
    } else {
      _flush();
    }
  }

  void _flush() {
    if (!_current || _writing != null || _next == null) return;
    if (_next == _saved) {
      _next = null;
      return;
    }
    _writing = _drain().whenComplete(() => _writing = null);
  }

  Future<void> _drain() async {
    while (_current && _next != null) {
      final next = _next!;
      _next = null;
      if (_saved == next) continue;
      await _send('PATCH', 'progress', {
        'lastReadPosition': next.$1,
        'readingPercentage': next.$2,
        'baseProgressHlc': _base,
      });
    }
  }

  Future<void> _send(
      String method, String action, Map<String, dynamic> body) async {
    if (!_current) return;
    try {
      final receipt = await connection.run(() => connection.client.onlineJson(
          method, '$_path/$action',
          data: {...body, 'fileSha256': book.blob.fileSha256}));
      if (!_current) return;
      if (action == 'progress') {
        // A stale base returns HTTP 200 with the *other* reader's position.
        // Never adopt that clock to force a subsequent local write through.
        if (receipt['bookKey'] != book.record.bookKey ||
            receipt['fileSha256'] != book.blob.fileSha256 ||
            receipt['isDeleted'] == true ||
            receipt['lastReadPosition'] != body['lastReadPosition'] ||
            receipt['readingPercentage'] != body['readingPercentage'] ||
            receipt['progressHlc'] is! String) {
          changed();
          return;
        }
        _saved = (
          body['lastReadPosition'] as String,
          body['readingPercentage'] as double
        );
        _base = receipt['progressHlc'] as String;
      } else if (action == 'opened'
          ? receipt['lastReadAtIso'] == null
          : receipt['ok'] != true) {
        changed();
      }
    } catch (_) {
      changed();
    }
  }

  Future<void> _time({bool finish = false}) async {
    final period = _clock.take(finish: finish);
    if (period == null) return;
    await _send('POST', 'reading-time', {
      'deltaSeconds': period.seconds,
      'date': period.start.toIso8601String().substring(0, 10),
      'idempotencyKey': const Uuid().v4(),
    });
  }

  Future<void> _tick() async {
    await _time();
    if (!active || _writing != null) return;
    final base = _base;
    try {
      final latest = await connection
          .run(() => connection.client.lookupBook(book.record.bookKey));
      // If our own write raced this read, its conditional receipt decides.
      if (!active || _writing != null || _base != base) return;
      if (latest == null ||
          latest.record.isDeleted ||
          latest.blob.fileSha256 != book.blob.fileSha256 ||
          latest.record.progressHlc.encode() != base) {
        changed();
      }
    } catch (_) {
      changed();
    }
  }

  Future<void> finish() => _closing ??= _finish();

  Future<void> _finish() async {
    _timer?.cancel();
    _delay?.cancel();
    if (!_current) return;
    _flush();
    await Future.wait([_opening, _writing, _checkpoint, _time(finish: true)]
        .whereType<Future<void>>());
  }
}
