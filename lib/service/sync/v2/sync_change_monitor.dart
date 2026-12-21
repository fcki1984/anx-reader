import 'dart:collection';
import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'preference_groups.dart';
import 'provider_settings_sync.dart';
import 'reading_data.dart';
import 'sync_dirty_tracker.dart';
import 'sync_optional_modules.dart';
import 'sync_v2_report.dart';

class SyncChangeSnapshot {
  SyncChangeSnapshot._(this._account, this._values, this.hasChanges,
      [this._untouched]);
  final String? _untouched;

  final String? _account;
  final Map<SyncV2Module, String> _values;
  final bool hasChanges;
}

/// Keep fingerprints in memory only. Cold start always reconciles enabled
/// groups from their durable local stores, including after a failed upload.
class SyncChangeMonitor {
  SyncChangeMonitor._();
  static final instance = SyncChangeMonitor._();
  final _tracker = SyncDirtyTracker.instance;
  final _published = <(String, SyncV2Module), String>{};
  SyncChangeSnapshot? _observed;

  // A cold start needs reconciliation but is not evidence of a local edit.
  // Keep the UI baseline separate from the conservative publication check.
  final _initial = <(String, SyncV2Module), String>{};
  final pendingChanges = ValueNotifier<Map<SyncV2Module, DateTime>>(const {});

  void _observeAccount() {
    final current = _observed = capture();
    final account = current._account;
    if (account != null) {
      for (final entry in current._values.entries) {
        _initial.putIfAbsent((account, entry.key), () => entry.value);
      }
    }
    _updatePending(current);
  }

  void refreshPendingChanges() {
    if (_observed != null) _updatePending(capture());
  }

  final _pendingHashes = <SyncV2Module, String>{};
  void _updatePending(SyncChangeSnapshot current) {
    final account = current._account;
    final previous = pendingChanges.value;
    final next = <SyncV2Module, DateTime>{};
    final hashes = <SyncV2Module, String>{};
    if (account != null) {
      for (final entry in current._values.entries) {
        final key = (account, entry.key);
        if (entry.value != (_published[key] ?? _initial[key])) {
          hashes[entry.key] = entry.value;
          next[entry.key] = _pendingHashes[entry.key] == entry.value
              ? previous[entry.key] ?? DateTime.now()
              : DateTime.now();
        }
      }
    }
    _pendingHashes
      ..clear()
      ..addAll(hashes);
    if (!mapEquals(previous, next)) pendingChanges.value = next;
  }

  String? get _account {
    final prefs = Prefs();
    return prefs.webdavStatus && prefs.syncV2Enabled
        ? prefs.syncAccountScope
        : null;
  }

  static String _digest(Map<String, Object?> entries) => sha256
      .convert(utf8.encode(jsonEncode(SplayTreeMap.of(entries))))
      .toString();

  String _settings(Prefs prefs, {Set<String>? except}) {
    final general = prefs.syncGeneralSettings;
    final credentials = general && prefs.syncAiApiKeys;
    final appearance = prefs.syncAppearanceSettings;
    final local = prefs.prefs;
    final access = PreferenceAccess.current();
    final entries = <String, Object?>{
      // Newly authorized groups may need to pull data even on a fresh device.
      'groups': [
        general,
        credentials,
        appearance,
        ...access.grants.map((e) => e.toString())
      ],
      if ((general && access.legacyAllows('selectedAiService') ||
              access.enabled(PreferenceGroup.ai)) &&
          !credentials &&
          local.containsKey('aiProviders'))
        for (final model in ProviderSettingsSync.defaultModels({
          'type': 'string',
          'value': local.get('aiProviders'),
        }).entries)
          '$aiDefaultModelPrefix${model.key}': model.value,
      for (final key in local.getKeys())
        if (access.active.any((g) => g.matches(key)) ||
            access.legacyAllows(key) &&
                SyncOptionalModules.isKeySelectedForSync(key,
                    syncGeneral: general,
                    syncApiKeys: credentials,
                    syncAppearance: appearance))
          key: local.get(key),
    };
    if (except != null) entries.removeWhere((k, _) => except.contains(k));
    return _digest(entries);
  }

  /// Synchronous so that pausing immediately after an edit cannot race the
  /// timer. OCR saves have their own revision to avoid scanning PDF files.
  SyncChangeSnapshot capture({Set<String>? except}) {
    final account = _account;
    final values = <SyncV2Module, String>{};
    if (account == null) return SyncChangeSnapshot._(null, values, false);
    final prefs = Prefs();
    if (prefs.syncGeneralSettings ||
        prefs.syncAppearanceSettings ||
        PreferenceAccess.current().active.isNotEmpty) {
      try {
        values[SyncV2Module.settings] = _settings(prefs);
      } on JsonUnsupportedObjectError {
        // A non-finite numeric preference cannot be serialized.
        values[SyncV2Module.settings] = 'invalid';
      }
    }
    for (final kind in ReadingData.enabled) {
      try {
        values[kind.module] = kind == ReadingData.corrections
            ? OcrStore.editRevision.value.toString()
            : _digest(const ReadingDataStore().readPreferences(kind));
      } catch (_) {
        // Leave malformed records to the module's normal error reporting.
        // The other groups and the library can still sync.
        values[kind.module] = 'invalid';
      }
    }
    final changed = values.entries
        .any((entry) => _published[(account, entry.key)] != entry.value);
    return SyncChangeSnapshot._(account, values, changed,
        except == null ? null : _settings(prefs, except: except));
  }

  // Remote values are a new baseline, not a local edit. Never adopt the
  // whole latest snapshot: other groups can change while a PUT is pending.
  SyncChangeSnapshot afterPull(SyncChangeSnapshot started,
      SyncChangeSnapshot beforeWrite, Set<String> appliedKeys) {
    const key = SyncV2Module.settings;
    if (started._account == null ||
        started._account != _account ||
        started._account != beforeWrite._account ||
        started._values[key] != beforeWrite._values[key]) {
      return started;
    }
    // Ignore any unrelated local edit made while preferences were written.
    final changed = _settings(Prefs(), except: appliedKeys);
    if (beforeWrite._untouched != changed) return started;
    return SyncChangeSnapshot._(started._account,
        {...started._values, key: _settings(Prefs())}, started.hasChanges);
  }

  // Choosing a source outside a library sync must not acknowledge pending
  // uploads for this account (especially keys or roles not covered by it).
  void acceptPulledSettings(
      SyncChangeSnapshot before, Set<String> appliedKeys) {
    const key = SyncV2Module.settings;
    final account = before._account;
    if (account == null || account != _account || _observed == null) return;
    final id = (account, key);
    if (before._values[key] != (_published[id] ?? _initial[id])) return;
    final updated = afterPull(before, before, appliedKeys);
    if (identical(updated, before)) return;
    _initial[id] = updated._values[key]!;
    if (_published.containsKey(id)) _published[id] = updated._values[key]!;
    _observed = updated;
    refreshPendingChanges();
  }

  /// Only acknowledge what was visible before the run. A later edit can be
  /// made after settings.json was written but before manifest publication.
  void published(
      SyncChangeSnapshot snapshot, Map<SyncV2Module, SyncV2Status> modules) {
    final account = snapshot._account;
    if (account == null || account != _account) return;
    for (final entry in snapshot._values.entries) {
      if (modules[entry.key] == SyncV2Status.completed) {
        _published[(account, entry.key)] = entry.value;
      }
    }
    if (_observed != null) {
      _observed = snapshot;
      refreshPendingChanges();
      // Also catch direct preference writes made during a network operation.
      _tracker.scheduleSettingsCheck();
    }
  }

  bool _changedSinceCheck() {
    final previous = _observed;
    if (previous == null) return false;
    final current = capture();
    _observed = current;
    _updatePending(current);
    return Prefs().autoSync &&
        current.hasChanges &&
        current._account == previous._account &&
        current._values.entries.any((e) =>
            e.value != previous._values[e.key] &&
            e.value != _published[(current._account, e.key)]);
  }

  void _preferencesChanged() {
    _tracker.selectAccount(Prefs().syncAccountScope);
    final account = _account;
    if (account != _observed?._account) {
      _tracker.cancelPendingDebounce();
      pendingChanges.value = const {};
      _observeAccount();
      return;
    }
    if (account == null) {
      _tracker.cancelPendingDebounce();
      return;
    }
    _tracker.scheduleSettingsCheck();
  }

  void start(void Function() onSync) {
    stop();
    _tracker.selectAccount(Prefs().syncAccountScope);
    _observeAccount();
    _tracker.setDebouncedSyncCallback(() {
      if (Prefs().autoSync &&
          _account != null &&
          _account == _observed?._account) {
        onSync();
      }
    }, settingsChanged: _changedSinceCheck);
    Prefs().addListener(_preferencesChanged);
    PersonalMemory.changes.addListener(_tracker.scheduleSettingsCheck);
    OcrStore.editRevision.addListener(_tracker.scheduleSettingsCheck);
  }

  void stop() {
    if (_observed == null) return;
    _tracker.setDebouncedSyncCallback(null);
    Prefs().removeListener(_preferencesChanged);
    PersonalMemory.changes.removeListener(_tracker.scheduleSettingsCheck);
    OcrStore.editRevision.removeListener(_tracker.scheduleSettingsCheck);
    _observed = null;
  }

  void resetForTesting() {
    stop();
    _published.clear();
    _initial.clear();
    _pendingHashes.clear();
    pendingChanges.value = const {};
  }
}
