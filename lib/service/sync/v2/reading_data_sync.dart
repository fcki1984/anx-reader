import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'hlc.dart';
import 'reading_data.dart';
import 'sync_meta_store.dart';
import 'thought_conflicts.dart';
import 'thought_versions.dart';

typedef ReadingConflict = ({
  String account,
  ReadingData kind,
  String id,
  ThoughtVersions versions,
  String? local,
});

typedef PendingReadingItem = ({String name, int? page, bool removed});

/// As with private thoughts, two offline edits are independent heads. Only
/// explicit review can supersede both. The selected local head is private.
class _Snapshot {
  final entries = <String, ThoughtVersions>{};
  final displayed = <String, HlcTimestamp>{};

  String? value(String id) => entries[id]?.heads[displayed[id]];

  String encode(ReadingData kind, {bool local = false}) => jsonEncode({
        'version': 1,
        'kind': kind.name,
        'records': {for (final id in entries.keys) id: entries[id]!.toJson()},
        if (local)
          'displayed': {
            for (final e in displayed.entries) e.key: e.value.encode()
          }
      });

  bool sameRecords(_Snapshot? other) {
    if (other == null || entries.length != other.entries.length) return false;
    return entries.entries.every((e) =>
        jsonEncode(e.value.toJson()) ==
        jsonEncode(other.entries[e.key]?.toJson()));
  }

  static _Snapshot parse(ReadingData kind, String? text, {bool local = false}) {
    final snapshot = _Snapshot();
    if (text == null) return snapshot;
    final data = jsonDecode(text) as Map;
    if (data['version'] != 1 || data['kind'] != kind.name) {
      throw const FormatException('Unknown sync document');
    }
    for (final e in (data['records'] as Map).entries) {
      final id = e.key as String;
      final versions = ThoughtVersions.fromJson(e.value);
      for (final raw in versions.heads.values) {
        kind.validate(id, raw);
      }
      snapshot.entries[id] = versions;
      if (local) {
        final stamp = HlcTimestamp.parse(data['displayed'][id]);
        if (!versions.heads.containsKey(stamp)) {
          throw const FormatException('Missing local version');
        }
        snapshot.displayed[id] = stamp;
      }
    }
    return snapshot;
  }
}

/// One atomic document per device and category. No shared manifest field:
/// older clients may rewrite their manifests and still leave every copy intact.
class ReadingDataSync {
  ReadingDataSync(this.meta, {this.store = const ReadingDataStore()});

  final SyncMetaStore meta;
  final ReadingDataStore store;
  static final _busy = <(SyncMetaStore, ReadingData)>{};

  Future<File> _file(String scope, ReadingData kind) async {
    _check(scope, kind);
    final root = await meta.readingDataDirectory;
    final device = await meta.getOrCreateDeviceId();
    if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(device)) {
      throw const FormatException('Invalid sync device');
    }
    return File(p.join(root.path, device, scope, '${kind.name}.json'));
  }

  Future<_Snapshot> _load(String scope, ReadingData kind) async {
    final file = await _file(scope, kind);
    try {
      return _Snapshot.parse(kind, await file.readAsString(), local: true);
    } on PathNotFoundException {
      return _Snapshot();
    }
  }

  Future<void> _save(String scope, ReadingData kind, _Snapshot snapshot) async {
    final file = await _file(scope, kind);
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    try {
      await temp.writeAsString(snapshot.encode(kind, local: true), flush: true);
      _check(scope, kind);
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  void _check(String scope, ReadingData kind) {
    if ((meta.accountScope != null && meta.accountScope != scope) ||
        !kind.allowed(scope)) {
      throw StateError('Reading data sync is no longer authorized');
    }
  }

  Future<void> _exclusive(
      ReadingData kind, Future<void> Function() task) async {
    final key = (meta, kind);
    if (!_busy.add(key)) throw const ThoughtChangedDuringSync();
    try {
      await task();
    } finally {
      _busy.remove(key);
    }
  }

  // Requested only by the open panel, never by the sync timer. Compare
  // with the last locally applied revision. Do not retain prompts, private
  // memory text or OCR paragraphs in activity reports.
  Future<List<PendingReadingItem>> localEdits(ReadingData kind) async {
    final scope = ReadingData.account;
    if (scope == null || !kind.allowed(scope)) return [];
    final baseline = await _load(scope, kind);
    _check(scope, kind);
    final current = await store.read(kind);
    _check(scope, kind);
    final items = <PendingReadingItem>[];
    for (final id in {...current.keys, ...baseline.entries.keys}) {
      final old = baseline.value(id);
      final raw = current[id];
      if (old == raw) continue;
      if (kind == ReadingData.corrections) {
        final page = int.tryParse(id.split('/').last);
        if (page != null && id.length > 8) {
          items.add(
              (name: id.substring(0, 8), page: page, removed: raw == null));
        }
      } else {
        final data = jsonDecode(raw ?? old!) as Map;
        final name = switch (kind) {
          ReadingData.replacements => data['find'] as String,
          ReadingData.memories => [
              ...List<String>.from(data['tags']),
              '#$id',
            ].join(' · '),
          _ => data['name'] as String,
        };
        items.add((name: name, page: null, removed: raw == null));
      }
    }
    return items;
  }

  Future<List<ReadingConflict>> pending() async {
    final scope = ReadingData.account;
    if (scope == null) return [];
    final result = <ReadingConflict>[];
    for (final kind in ReadingData.enabled) {
      final snapshot = await _load(scope, kind);
      for (final e in snapshot.entries.entries) {
        if (e.value.pending) {
          result.add((
            account: scope,
            kind: kind,
            id: e.key,
            versions: e.value,
            local: snapshot.value(e.key)
          ));
        }
      }
    }
    return result.where((e) => e.kind.allowed(scope)).toList();
  }

  Future<void> resolve(ReadingConflict conflict, String? chosen) =>
      _exclusive(conflict.kind, () async {
        final (:account, :kind, :id, :versions, :local) = conflict;
        void check() => _check(account, kind);
        check();
        final snapshot = await _load(account, kind);
        final current = snapshot.entries[id];
        if (current == null ||
            !current.pending ||
            current.conflict != versions.conflict ||
            snapshot.value(id) != local ||
            !current.heads.containsValue(chosen) ||
            (await store.read(kind))[id] != local) {
          throw const ThoughtChangedDuringSync();
        }
        final clock = HlcClock(
            nodeId: await meta.getOrCreateDeviceId(),
            initial: current.ordered.first);
        final stamp = clock.tick();
        await store.apply(kind, {id: chosen}, check, expected: {id: local});
        snapshot.entries[id] = current.write(stamp, chosen);
        snapshot.displayed[id] = stamp;
        await _save(account, kind, snapshot);
      });

  Future<void> sync({
    required String account,
    required ReadingData kind,
    required SyncClientBase client,
    required String device,
    required List<String> peers,
    required VoidCallback onUploaded,
    required VoidCallback onApplied,
  }) =>
      _exclusive(kind, () async {
        void check() {
          _check(account, kind);
          if (Prefs().webdavAccountId(client.config) != account) {
            throw StateError('WebDAV destination changed');
          }
        }

        String path(String id) {
          if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id)) {
            throw const FormatException('Invalid sync device');
          }
          return 'anx/sync_v2/devices/$id/reading-${kind.name}.json';
        }

        check();
        final baseline = await _load(account, kind);
        final incoming = <String, ThoughtVersions>{};
        _Snapshot? uploaded;
        final clock = HlcClock(nodeId: device);
        for (final source in [device, ...peers]) {
          check();
          final bytes = await client.readBytes(path(source));
          if (bytes == null) continue;
          final text = utf8.decode(bytes);
          final remote = _Snapshot.parse(kind, text);
          if (source == device) uploaded = remote;
          for (final e in remote.entries.entries) {
            incoming[e.key] = incoming[e.key]?.merge(e.value) ?? e.value;
          }
        }
        check();
        final local = await store.read(kind);
        final next = _Snapshot();
        final updates = <String, String?>{};
        final ids = {...local.keys, ...baseline.entries.keys, ...incoming.keys};
        for (final id in ids) {
          final value = local[id];
          final other = incoming[id];
          var known = baseline.entries[id];
          if (known != null && known.ordered.first > clock.current) {
            clock.observe(known.ordered.first);
          }
          if (other != null && other.ordered.first > clock.current) {
            clock.observe(other.ordered.first);
          }
          if (known == null &&
              value != null &&
              other?.heads.containsValue(value) == true) {
            known = other;
          } else if (value != baseline.value(id)) {
            kind.validate(id, value);
            final stamp = clock.tick();
            if (known == null) {
              known = ThoughtVersions.initial(stamp, value);
            } else if (known.pending) {
              // Editing the visible copy must not discard the other device's edit.
              final current = ThoughtVersions.initial(
                  baseline.displayed[id]!, baseline.value(id));
              known = known.merge(current.write(stamp, value));
            } else {
              known = known.write(stamp, value);
            }
          }
          final merged = known == null
              ? other!
              : other == null
                  ? known
                  : known.merge(other);
          next.entries[id] = merged;
          next.displayed[id] = merged.ordered.firstWhere(
              (s) => merged.heads[s] == value,
              orElse: () => merged.primary);
          if (next.value(id) != value) updates[id] = next.value(id);
        }
        check();
        if (updates.isNotEmpty) {
          await store.apply(kind, updates, check, expected: local);
          onApplied();
        }
        // Commit local revisions before the PUT. Retrying an interrupted PUT
        // republishes exactly these versions, including any deletion or choice.
        if (!mapEquals(next.displayed, baseline.displayed) ||
            !next.sameRecords(baseline)) {
          await _save(account, kind, next);
        }
        // Preserve the local order for first import, but do not upload again
        // just because a device enumerated preferences in a different order.
        if (next.entries.isNotEmpty && !next.sameRecords(uploaded)) {
          final text = next.encode(kind);
          check();
          final token = CancelToken();
          void cancelIfDisabled() {
            if (!kind.allowed(account) ||
                Prefs().webdavAccountId(client.config) != account) {
              token.cancel('Reading data sync disabled');
            }
          }

          Prefs().addListener(cancelIfDisabled);
          try {
            await client.writeBytesAtomic(
                path(device), Uint8List.fromList(utf8.encode(text)),
                cancelToken: token);
            check();
            onUploaded();
          } finally {
            Prefs().removeListener(cancelIfDisabled);
          }
        }
      });
}
