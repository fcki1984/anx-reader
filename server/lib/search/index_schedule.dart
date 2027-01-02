import 'dart:async';
import 'dart:convert';

import '../services/daily_retry.dart';
import '../services/service_log.dart';
import 'fts_service.dart';
import 'semantic_index.dart';

/// One optional daily pass per cloud library. A closed browser, a different
/// host timezone or opening a second tab must not change its execution time.
class IndexSchedule {
  IndexSchedule(this.fts,
      {DateTime Function()? clock, bool serving = true, this.logs})
      : _clock = clock ?? DateTime.now {
    final raw = fts.db.getMeta(_key);
    if (raw.isNotEmpty) {
      final settings = jsonDecode(raw) as Map<String, dynamic>;
      _revision = settings['revision'];
      _enabled = settings['enabled'];
      _time = settings['time'];
      _offset = settings['utcOffsetMinutes'];
      _mode = settings['mode'];
      _next = settings['nextRunMs'];
      _last = settings['last'];
      _due = settings['dueAtMs'];
      _failures = settings['failures'] ?? 0;
    }
    if (_last?['state'] == 'running') {
      _last!['state'] = 'interrupted';
      if (_enabled) _next = _due ?? _now;
    }
    if (serving) start();
  }

  // Opening a library for a CLI backup or verification is not a request
  // to run its background jobs. Only the serving process enables the timer.
  bool _serving = false;
  void start() {
    if (_serving || _closed) return;
    _serving = true;
    _arm();
  }

  static const _key = 'search_daily_schedule';
  final FtsSearchService fts;
  final ServiceLog? logs;
  final DateTime Function() _clock;
  int _revision = 0, _offset = 0;
  bool _enabled = false, _closed = false;
  String _time = '03:00', _mode = 'keywords';
  int? _next, _due;
  int _failures = 0;
  Timer? _timer;
  Map<String, dynamic>? _last;
  Future<void>? _task;
  int get _now => _clock().millisecondsSinceEpoch;
  Future<void> get idle => _task ?? Future.value();
  Map<String, dynamic> get status => {
        'revision': _revision,
        'enabled': _enabled,
        'mode': _mode,
        'time': _time,
        'utcOffsetMinutes': _offset,
        if (_next != null) 'nextRunMs': _next,
        if (_last != null) 'last': _last,
        if (_due != null) 'dueAtMs': _due,
        if (_failures != 0) 'failures': _failures,
      };

  int _nextAfter(int now) {
    final day = DateTime.fromMillisecondsSinceEpoch(now, isUtc: true)
        .add(Duration(minutes: _offset));
    final [hour, minute] = _time.split(':').map(int.parse).toList();
    final slot = DateTime.utc(day.year, day.month, day.day, hour, minute)
        .subtract(Duration(minutes: _offset))
        .millisecondsSinceEpoch;
    return slot <= now ? slot + Duration.millisecondsPerDay : slot;
  }

  void _save() => fts.db.setMeta(_key, jsonEncode(status));

  Map<String, dynamic> configure(Map<String, dynamic> value) {
    final enabled = value['enabled'],
        mode = value['mode'],
        time = value['time'],
        offset = value['utcOffsetMinutes'],
        revision = value['revision'];
    if (enabled is! bool ||
        mode is! String ||
        !{'keywords', 'semantic', 'both'}.contains(mode) ||
        time is! String ||
        !RegExp(r'^([01]\d|2[0-3]):[0-5]\d$').hasMatch(time) ||
        offset is! int ||
        offset < -720 ||
        offset > 840 ||
        revision is! int) {
      throw const FormatException('定时索引设置无效。');
    }
    if (revision != _revision || _closed) {
      throw const SemanticUnavailable('定时索引设置已变化，请刷新后再试。');
    }
    final old = (
      _revision,
      _enabled,
      _time,
      _offset,
      _mode,
      _next,
      _due,
      _failures,
      _last
    );
    if (_last?['state'] == 'running')
      _last = {...?_last, 'state': 'interrupted'};
    _due = null;
    _failures = 0;
    _revision++;
    _enabled = enabled;
    _time = time;
    _offset = offset;
    _mode = mode;
    _next = enabled ? _nextAfter(_now) : null;
    try {
      _save();
    } catch (_) {
      _revision = old.$1;
      _enabled = old.$2;
      _time = old.$3;
      _offset = old.$4;
      _mode = old.$5;
      _next = old.$6;
      _due = old.$7;
      _failures = old.$8;
      _last = old.$9;
      rethrow;
    }
    _arm();
    return status;
  }

  void _arm() {
    _timer?.cancel();
    if (!_serving || _closed || _task != null || !_enabled || _next == null)
      return;
    _timer = Timer(Duration(milliseconds: _next! - _now), check);
  }

  Future<void> check() async {
    if (!_serving || _closed || !_enabled || _next == null || _task != null)
      return;
    if (_now < _next!) {
      _arm();
      return;
    }
    _timer?.cancel();
    final revision = _revision;
    final watch = Stopwatch()..start();
    final slot = _nextAfter(_now) - Duration.millisecondsPerDay;
    if (_due == null || _due! < slot) {
      _due = slot;
      _failures = 0;
    }
    final last = _last = <String, dynamic>{
      'atMs': _now,
      'mode': _mode,
      'state': 'running'
    };
    try {
      // Keep the due time durable until this incremental scan finishes.
      // Current books are skipped when the host resumes an interrupted run.
      _save();
      await (_task = _run(_mode, revision));
    } catch (_) {
      last['state'] = 'failed';
    } finally {
      _task = null;
      if (!_closed && revision == _revision) {
        final state = last['state'];
        // Do not skip a regular slot crossed by an overdue increment.
        final now = _now, next = slot + Duration.millisecondsPerDay;
        if (state == 'busy' || state == 'failed') {
          if (state == 'failed') _failures++;
          _next = retryAt(now, next, state == 'busy' ? 0 : _failures);
        } else {
          _next = next;
          _due = null;
          _failures = 0;
        }
        try {
          _save();
        } catch (_) {
          last['state'] = 'failed';
          _due ??= last['atMs'];
          if (state != 'failed') _failures++;
          _next = retryAt(now, next, _failures);
        }
        final result = last['state'];
        logs?.record(LogCategory.search,
            operation: LogOperation.scheduleIndex,
            durationMs: watch.elapsedMilliseconds,
            cancelled: result == 'interrupted',
            level: const {'busy', 'partial', 'modelUnavailable'}.contains(result)
                ? LogLevel.warning
                : null,
            code: switch (result) {
              'complete' => null,
              'busy' => 'index_busy',
              'partial' => 'index_partial',
              'interrupted' => 'index_paused',
              'modelUnavailable' => 'index_model',
              _ => 'failed',
            });
      }
      _arm();
    }
  }

  Future<void> _run(String mode, int revision) async {
    final last = _last!;
    bool active() => !_closed && revision == _revision;
    final semantic = fts.semantics;
    final model = semantic.selected;
    if (fts.building || semantic.running) {
      last['state'] = 'busy';
      return;
    }
    if (mode != 'semantic') {
      final report = await fts.reindexLibrary(active: active);
      if (!active()) return;
      last['keywords'] = report['booksWithText'];
      if (report['indexError'] == true) {
        last['state'] = 'failed';
        return;
      }
      if ((report['incompleteBooks'] ?? 0) > 0 ||
          report['booksProcessed'] != report['booksWithText'] ||
          (report['pendingBooks'] ?? 0) > 0) last['keywordError'] = true;
    }
    if (mode != 'keywords') {
      if (_closed || revision != _revision) {
        last['state'] = 'interrupted';
        return;
      }
      if (semantic.paused) {
        last['state'] = 'interrupted';
        return;
      }
      if (model == null ||
          semantic.selected != model ||
          !await semantic.files.available(model)) {
        last['state'] = 'modelUnavailable';
        return;
      }
      if (_closed || revision != _revision || semantic.selected != model) {
        last['state'] = 'interrupted';
        return;
      }
      if (semantic.running || fts.building) {
        last['state'] = 'busy';
        return;
      }
      final pending = semantic.pending(model);
      last['semantic'] = 0;
      if (pending.isNotEmpty) {
        try {
          await semantic.change('build', model.key,
              selection: pending, active: () => active() && !semantic.paused);
        } on SemanticUnavailable {
          last['state'] = semantic.running || fts.building
              ? 'busy'
              : semantic.paused || semantic.selected != model
                  ? 'interrupted'
                  : 'failed';
          return;
        }
        await semantic.idle;
        if (!active()) return;
        final count = semantic.countReady(model, pending);
        last['semantic'] = count;
        if (semantic.paused) {
          last['state'] = 'interrupted';
          return;
        }
        if (semantic.hasErrors || count < pending.length) {
          // Only transient failures remain eligible for another attempt.
          // Empty or unreadable originals and fixed extraction gaps do not.
          final remaining = semantic.pending(model);
          last['state'] = semantic.buildInterrupted ||
                  pending.keys.any(remaining.containsKey)
              ? 'failed'
              : 'partial';
          return;
        }
      }
    }
    last['state'] = last['keywordError'] == true ? 'partial' : 'complete';
  }

  void stop() {
    _closed = true;
    _timer?.cancel();
  }
}
