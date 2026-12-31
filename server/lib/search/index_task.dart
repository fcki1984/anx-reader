import 'dart:convert';

import '../db/cloud_database.dart';

/// The last attempt for one kind of index. Never retain a book title, text,
/// local path or exception message. Resolve names against the live catalogue.
class IndexTask {
  IndexTask(this.db, this.kind);

  final CloudDatabase db;
  final String kind;
  final _failures = <String, Map<String, String>>{};
  int? _started;
  int get failed => _failures.length;
  bool failedFor(String? book) =>
      book == null ? failed > 0 : _failures.containsKey(book);

  void start() {
    _started = DateTime.now().millisecondsSinceEpoch;
    _failures.clear();
  }

  void fail(String book, String sha, String reason) {
    _failures[book] = {'bookKey': book, 'fileSha256': sha, 'reason': reason};
  }

  String get _key => 'search_last_task_$kind';

  Map<String, dynamic> get _report =>
      {'atMs': _started, 'failures': _failures.values.toList()};

  void finish() {
    if (_started == null) return;
    db.setMeta(_key, _failures.isEmpty ? '' : jsonEncode(_report));
    _started = null;
  }

  Map<String, dynamic>? report(Map<String, String?> editions) {
    final stored = db.getMeta(_key);
    if (_started == null && stored.isEmpty) return null;
    final data = _started != null ? _report : jsonDecode(stored) as Map;
    final visible = [
      for (final failure in data['failures'] as List)
        if (editions[failure['bookKey']] == failure['fileSha256'])
          {'bookKey': failure['bookKey'], 'reason': failure['reason']}
    ];
    return visible.isEmpty
        ? null
        : {'kind': kind, 'atMs': data['atMs'], 'failures': visible};
  }
}
