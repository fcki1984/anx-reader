import 'dart:async';

/// Tracks local mutations across core SQLite tables, AI history, and settings
/// so Sync v2 can skip no-op uploads and coalesce rapid bursts with debouncing.
class SyncDirtyTracker {
  SyncDirtyTracker._();

  static final SyncDirtyTracker instance = SyncDirtyTracker._();

  int _localRevision = 0;
  int _lastSyncedRevision = 0;
  bool _coreDirty = false;
  bool _aiHistoryDirty = false;
  bool _settingsDirty = false;
  // Other tasks may still be editing the book or chat while SQLite awaits.
  static final _suppressionKey = Object();
  bool get _suppressRecording => Zone.current[_suppressionKey] == true;
  Timer? _debounceTimer;
  void Function()? _onDebouncedSync;

  int get localRevision => _localRevision;
  int get lastSyncedRevision => _lastSyncedRevision;
  bool get hasUnsyncedChanges =>
      _coreDirty ||
      _aiHistoryDirty ||
      _settingsDirty ||
      _localRevision > _lastSyncedRevision;

  bool get isCoreDirty => _coreDirty;
  bool get isAiHistoryDirty => _aiHistoryDirty;
  bool get isSettingsDirty => _settingsDirty;

  void setDebouncedSyncCallback(void Function()? callback) {
    _onDebouncedSync = callback;
  }

  /// Runs [action] while suppressing mutation recording (used when applying
  /// remote merged state into local storage so we don't mark it dirty again).
  Future<T> runSuppressed<T>(Future<T> Function() action) =>
      runZoned(action, zoneValues: {_suppressionKey: true});

  void markCoreDirty({bool scheduleDebouncedSync = false}) {
    if (_suppressRecording) return;
    _coreDirty = true;
    _localRevision++;
    if (scheduleDebouncedSync) {
      _scheduleDebounce();
    }
  }

  void markAiHistoryDirty({bool scheduleDebouncedSync = false}) {
    if (_suppressRecording) return;
    _aiHistoryDirty = true;
    _localRevision++;
    if (scheduleDebouncedSync) {
      _scheduleDebounce();
    }
  }

  void markSettingsDirty({bool scheduleDebouncedSync = false}) {
    if (_suppressRecording) return;
    _settingsDirty = true;
    _localRevision++;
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
    if (revision >= _lastSyncedRevision) {
      _lastSyncedRevision = revision;
    }
    if (revision >= _localRevision) {
      if (clearCore) _coreDirty = false;
      if (clearAiHistory) _aiHistoryDirty = false;
      if (clearSettings) _settingsDirty = false;
    }
  }

  void _scheduleDebounce() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(seconds: 6), () {
      _onDebouncedSync?.call();
    });
  }

  void cancelPendingDebounce() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
  }

  void resetForTesting() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _localRevision = 0;
    _lastSyncedRevision = 0;
    _coreDirty = false;
    _aiHistoryDirty = false;
    _settingsDirty = false;
    _onDebouncedSync = null;
  }
}
