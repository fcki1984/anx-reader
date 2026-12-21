import 'dart:async';

import 'package:flutter/foundation.dart';

// The local library itself is shared across sign-ins. Its activity panel and
// delivery acknowledgements belong to the account that observed the edits.
class _PendingEdits {
  int lastSynced = 0;
  (int, DateTime)? core, history, settings;
  final books = <int, (int, DateTime)>{};
  final chats = <String, (int, DateTime, String?, bool)>{};
}

/// Tracks local mutations across core SQLite tables, AI history, and settings
/// so Sync v2 can skip no-op uploads and coalesce rapid bursts with debouncing.
class SyncDirtyTracker extends ChangeNotifier {
  SyncDirtyTracker._();

  static final SyncDirtyTracker instance = SyncDirtyTracker._();

  int _localRevision = 0;
  final _accounts = <String?, _PendingEdits>{};
  String? _scope;
  _PendingEdits _edits = _PendingEdits();

  void selectAccount(String? scope) {
    if (_scope == scope) return;
    cancelPendingDebounce();
    _accounts[_scope] = _edits;
    _edits = _accounts.remove(scope) ?? _PendingEdits();
    _scope = scope;
    notifyListeners();
  }

  // Other tasks may still be editing the book or chat while SQLite awaits.
  static final _suppressionKey = Object();
  bool get _suppressRecording => Zone.current[_suppressionKey] == true;
  Timer? _debounceTimer;
  void Function()? _onDebouncedSync;
  bool Function()? _settingsChanged;
  bool _syncRequested = false;

  int get localRevision => _localRevision;
  int get lastSyncedRevision => _edits.lastSynced;
  bool get hasUnsyncedChanges =>
      isCoreDirty || isAiHistoryDirty || isSettingsDirty;
  bool get isCoreDirty => _edits.core != null;
  DateTime? get coreChanged => _edits.core?.$2;
  bool get isAiHistoryDirty => _edits.history != null;
  DateTime? get aiHistoryChanged => _edits.history?.$2;
  bool get isSettingsDirty => _edits.settings != null;
  DateTime? get settingsChanged => _edits.settings?.$2;

  void setDebouncedSyncCallback(void Function()? callback,
      {bool Function()? settingsChanged}) {
    cancelPendingDebounce();
    _onDebouncedSync = callback;
    _settingsChanged = settingsChanged;
  }

  /// Most preference notifications concern local-only state. Check the
  /// enabled groups once after editing stops, without marking them all dirty.
  void scheduleSettingsCheck() {
    if (_suppressRecording || _settingsChanged == null) return;
    _scheduleDebounce(checkOnly: true);
  }

  /// Runs [action] while suppressing mutation recording (used when applying
  /// remote merged state into local storage so we don't mark it dirty again).
  Future<T> runSuppressed<T>(Future<T> Function() action) =>
      runZoned(action, zoneValues: {_suppressionKey: true});

  Map<int, DateTime> get changedBooks =>
      {for (final e in _edits.books.entries) e.key: e.value.$2};

  void markCoreDirty(
      {bool scheduleDebouncedSync = false,
      int? bookId,
      Iterable<int> bookIds = const []}) {
    if (_suppressRecording) return;
    final now = DateTime.now();
    _edits.core = (++_localRevision, now);
    if (bookId != null) _edits.books[bookId] = (_localRevision, now);
    for (final id in bookIds) {
      _edits.books[id] = (_localRevision, now);
    }
    notifyListeners();
    if (scheduleDebouncedSync) {
      _scheduleDebounce();
    }
  }

  // Session names are for this device's pending panel only. Never copy
  // messages, or retain names after the history has been cleared.

  Iterable<({DateTime time, String? title, bool removed})> get changedChats =>
      _edits.chats.values
          .toList()
          .reversed
          .map((e) => (time: e.$2, title: e.$3, removed: e.$4));

  void markAiHistoryDirty(
      {bool scheduleDebouncedSync = false,
      Map<String, String?> titles = const {},
      bool removed = false,
      bool cleared = false}) {
    if (_suppressRecording) return;
    final now = DateTime.now();
    _edits.history = (++_localRevision, now);
    if (cleared) _edits.chats.clear();
    for (final entry in titles.entries) {
      _edits.chats.remove(entry.key);
      _edits.chats[entry.key] = (_localRevision, now, entry.value, removed);
    }
    notifyListeners();
    if (scheduleDebouncedSync) {
      _scheduleDebounce();
    }
  }

  void markSettingsDirty({bool scheduleDebouncedSync = false}) {
    if (_suppressRecording) return;
    _edits.settings = (++_localRevision, DateTime.now());
    notifyListeners();
    if (scheduleDebouncedSync) {
      _scheduleDebounce();
    }
  }

  void markSyncedUpTo(
    int revision, {
    bool clearCore = true,
    bool clearAiHistory = false,
    bool clearSettings = false,
  }) {
    if (revision >= _edits.lastSynced) {
      _edits.lastSynced = revision;
    }
    if (clearCore) {
      _edits.books.removeWhere((_, change) => change.$1 <= revision);
    }
    if (clearAiHistory) {
      _edits.chats.removeWhere((_, change) => change.$1 <= revision);
    }
    if (clearCore && (_edits.core?.$1 ?? 0) <= revision) _edits.core = null;
    if (clearAiHistory && (_edits.history?.$1 ?? 0) <= revision) {
      _edits.history = null;
    }
    if (clearSettings && (_edits.settings?.$1 ?? 0) <= revision) {
      _edits.settings = null;
    }
    notifyListeners();
  }

  void _scheduleDebounce({bool checkOnly = false}) {
    if (_onDebouncedSync == null) return;
    if (!checkOnly) _syncRequested = true;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(seconds: 6), () {
      _debounceTimer = null;
      final requested = _syncRequested;
      _syncRequested = false;
      final settingsChanged = _settingsChanged?.call() == true;
      if (requested && hasUnsyncedChanges || settingsChanged) {
        _onDebouncedSync?.call();
      }
    });
  }

  void cancelPendingDebounce() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _syncRequested = false;
  }

  void resetForTesting() {
    setDebouncedSyncCallback(null);
    _scope = null;
    _accounts.clear();
    _edits = _PendingEdits();
    _localRevision = 0;
  }
}
