import 'dart:async';
import 'dart:convert';

import 'fts_service.dart';
import 'semantic_index.dart';

/// One optional daily pass per cloud library. A closed browser, a different
/// host timezone or opening a second tab must not change its execution time.
class IndexSchedule {
  IndexSchedule(this.fts, {DateTime Function()? clock})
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
    }
    // A stopped host should not start building at an unexpected hour. A task
    // interrupted by restart can be resumed manually or at the next slot.
    if (_enabled && (_next ?? 0) <= _now) _next = _nextAfter(_now);
    if (_last?['state'] == 'running') _last!['state'] = 'interrupted';
    _arm();
  }

  static const _key = 'search_daily_schedule';
  final FtsSearchService fts;
  final DateTime Function() _clock;
  int _revision = 0, _offset = 0;
  bool _enabled = false, _closed = false;
  String _time = '03:00', _mode = 'keywords';
  int? _next;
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
    final old = (_revision, _enabled, _time, _offset, _mode, _next);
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
      rethrow;
    }
    _arm();
    return status;
  }

  void _arm() {
    _timer?.cancel();
    if (_closed || !_enabled || _next == null) return;
    _timer = Timer(Duration(milliseconds: _next! - _now), check);
  }

  // Reserve the next day before starting work. A second tick must not repeat
  // a partially completed run. No delayed work is enqueued behind a manual job.
  Future<void> check() async {
    if (_closed || !_enabled || _next == null) return;
    final now = _now;
    if (now < _next!) {
      _arm();
      return;
    }
    _next = _nextAfter(now);
    _arm();
    if (_task != null) {
      // The active task commits the next time together with its result.
      return;
    }
    _last = {'atMs': now, 'mode': _mode, 'state': 'running'};
    try {
      _save();
      await (_task = _run(_mode, _revision));
    } catch (_) {
      _last!['state'] = 'failed';
    } finally {
      _task = null;
      if (!_closed) {
        try {
          _save();
        } catch (_) {
          _last!['state'] = 'failed';
        }
      }
    }
  }

  Future<void> _run(String mode, int revision) async {
    final last = _last!;
    final semantic = fts.semantics;
    final model = semantic.selected;
    if (fts.building || semantic.running) {
      last['state'] = 'busy';
      return;
    }
    if (mode != 'semantic') {
      final report = await fts.reindexLibrary();
      last['keywords'] = report['booksWithText'];
      if (report['indexError'] == true ||
          (report['incompleteBooks'] ?? 0) > 0 ||
          report['booksProcessed'] != report['booksWithText'] ||
          (report['pendingBooks'] ?? 0) > 0) last['keywordError'] = true;
    }
    if (mode != 'keywords') {
      if (_closed || revision != _revision) {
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
        await semantic.change('build', model.key, selection: pending);
        await semantic.idle;
        if (_closed) return;
        final count = semantic.countReady(model, pending);
        last['semantic'] = count;
        if (semantic.paused) {
          last['state'] = 'interrupted';
          return;
        }
        if (semantic.hasErrors || count < pending.length) {
          last['state'] = 'partial';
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
