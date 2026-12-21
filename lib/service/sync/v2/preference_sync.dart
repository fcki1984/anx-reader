import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'book_settings_codec.dart';
import 'hlc.dart';
import 'preference_groups.dart';
import 'provider_settings_sync.dart';
import 'service_settings_codec.dart';
import 'settings_source.dart';
import 'sync_dirty_tracker.dart';
import 'sync_meta_store.dart';
import 'sync_v2_report.dart';
import 'thought_versions.dart';
import 'work_preferences_codec.dart';

typedef _Values = Map<String, dynamic>;
typedef _Versions = Map<String, ThoughtVersions>;

class PreferenceIssue {
  PreferenceIssue(this.group, this.field, this.options, this.resolve,
      {this.failed = false});
  final bool failed;
  final PreferenceGroup group;
  final String field;
  final List<String> options;
  final Future<void> Function(int index) resolve;
}

String _hash(String data) => sha256.convert(utf8.encode(data)).toString();
String? _text(Object? value) => value == null ? null : jsonEncode(value);
dynamic _value(String? text) => text == null ? null : jsonDecode(text);
String _stateKey(PreferenceGroup g) => 'preferences.v1.${g.name}';
String _path(String device, PreferenceGroup g) =>
    'anx/sync_v2/devices/$device/preferences-${g.name}.json';

/// Register each independent setting, never an address and its key separately.
/// For an equal multi-writer result retain all heads, so a later edit observes
/// them all. A local projection is kept separately from the received version:
/// lacking a font or an installed book must never count as a deletion.
class PreferenceSync {
  PreferenceSync(this.store, this.access);
  final SyncMetaStore store;
  final PreferenceAccess access;
  static const _invalid = FormatException('Invalid settings group');
  static final _id = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
  static const _credentials = PreferenceGroup.credentials;
  static const _books = PreferenceGroup.books;

  void _check() {
    final current = PreferenceAccess.current();
    if (access.scope == null ||
        access.scope != store.accountScope ||
        current.scope != access.scope ||
        !setEquals(access.grants, current.grants) ||
        !Prefs().webdavStatus ||
        !Prefs().syncV2Enabled) {
      throw StateError('Sync permission changed');
    }
  }

  _Values _local() {
    final prefs = Prefs().prefs;
    return {for (final key in prefs.getKeys()) key: prefs.get(key)};
  }

  _Values _encode(PreferenceGroup group, Map<int, String> books) =>
      group.encode(_local(),
          books: books,
          includeKeys: access.includeServiceKeys,
          removedProviders: Prefs().removedAiProviders,
          removedTranslations: Prefs().removedTranslationServices);

  _Versions _parse(PreferenceGroup group, Map entries) {
    final all = <String, ThoughtVersions>{};
    for (final item in entries.entries) {
      final key = item.key as String;
      final raw = item.value as Map;
      final clean = <String, String?>{};
      for (final head in (raw['heads'] as Map).entries) {
        final v = group.sanitize({key: _value(head.value as String?)},
            includeKeys: access.includeServiceKeys);
        if (!v.containsKey(key)) {
          continue;
        }
        clean[head.key as String] = _text(v[key]);
      }
      if (clean.isEmpty) {
        continue;
      }
      final register =
          ThoughtVersions.fromJson({'heads': clean, 'seen': raw['seen']});
      if ([...register.heads.keys, ...register.seen.values]
          .any((s) => !_id.hasMatch(s.nodeId) || s.wallTimeMs <= 0))
        throw _invalid;
      all[key] = register;
    }
    return all;
  }

  // A device without key permission relays only the public fields of a
  // revision. Prefer the complete copy of that same revision when authorized.
  // Never take a key from a different address, edit or service.
  ThoughtVersions _merge(
      PreferenceGroup g, String key, ThoughtVersions? a, ThoughtVersions b) {
    if (a == null) return b;
    final combined = a.merge(b);
    if (!g.service || !access.includeServiceKeys) return combined;
    Map<String, dynamic>? updated;
    for (final stamp in combined.heads.keys) {
      final left = a.heads[stamp], right = b.heads[stamp];
      if (left == null || right == null || left == right) {
        continue;
      }
      String? redact(String text) =>
          _text(g.sanitize({key: _value(text)})[key]);
      final full = redact(left) == right
          ? left
          : redact(right) == left
              ? right
              : null;
      if (full == null || full == combined.heads[stamp]) {
        continue;
      }
      updated ??= combined.toJson();
      updated['heads'][stamp.encode()] = full;
    }
    return updated == null ? combined : ThoughtVersions.fromJson(updated);
  }

  Future<_Values> _state(PreferenceGroup group) async {
    final raw = await store.getKv(_stateKey(group));
    return raw == null ? {} : jsonDecode(raw) as _Values;
  }

  static _Values _snapshot(_Versions v) =>
      {for (final k in v.keys.toList()..sort()) k: v[k]!.toJson()};

  Future<void> sync({
    required SyncClientBase client,
    required HlcClock clock,
    required String device,
    required List<String> peers,
    required Database database,
    required void Function() onUploaded,
    required void Function() onApplied,
    required Future<void> Function(
            Set<String> keys, Future<void> Function() write)
        apply,
  }) async {
    _check();
    final source = await SettingsSource.read(client, store);
    Object? failure;
    for (final group in [
      if (access.enabled(_credentials)) _credentials,
      ...access.active.where((g) => g != _credentials)
    ]) {
      _check();
      if (group != _credentials &&
          source.device != null &&
          source.device != device &&
          !access.follows(group)) {
        continue;
      }
      final errorKey = 'preference.failed.${group.name}';
      try {
        await _syncGroup(group, client, clock, device, peers, database, source,
            onUploaded, onApplied, apply);
        if (await store.getKv(errorKey) != null) {
          await store.setKv(errorKey, null);
        }
      } catch (e) {
        _check();
        // Keep only the group and generation, never a service exception.
        await store.setKv(
            errorKey, group == _credentials ? '' : source.generation);
        if (SyncFailure.classify(e) == SyncFailure.access ||
            e is SyncPreconditionFailedException) {
          rethrow;
        }
        failure ??= e is FormatException || e is TypeError ? _invalid : e;
      }
    }
    if (failure != null) throw failure;
  }

  Future<void> _syncGroup(
      PreferenceGroup g,
      SyncClientBase client,
      HlcClock clock,
      String device,
      List<String> peers,
      Database db,
      SettingsSource source,
      void Function() uploaded,
      void Function() applied,
      Future<void> Function(Set<String>, Future<void> Function()) apply) async {
    final primary = g == _credentials ? null : source.device;
    final follower = primary != null && primary != device;
    final generation = g == _credentials ? '' : source.generation;
    if (follower && !access.follows(g)) return;
    final prev = await _state(g);
    final same = prev['generation'] == generation;
    final prior =
        same ? _parse(g, prev['entries'] as Map) : <String, ThoughtVersions>{};
    final incoming = <String, ThoughtVersions>{};
    final names = <String, String>{};
    final older = <_Values>[];
    void add(String key, ThoughtVersions other) {
      for (final stamp in [...other.heads.keys, ...other.seen.values]) {
        clock.observe(stamp);
      }
      incoming[key] = _merge(g, key, incoming[key], other);
    }

    if (primary != device) {
      for (final id in follower ? [primary] : peers) {
        if (id == device || !_id.hasMatch(id)) {
          continue;
        }
        _check();
        final bytes = await client.readBytes(_path(id, g));
        if (bytes == null) {
          // A legacy credential file is only a bootstrap source. Once a
          // connection has its own revision an old upload cannot resurrect it.
          if (g == _credentials) {
            final old =
                await client.readBytes('anx/sync_v2/devices/$id/settings.json');
            if (old != null) {
              final doc = jsonDecode(utf8.decode(old));
              if (doc['deviceId'] == id && doc['entries'] is _Values) {
                older.add({
                  'id': id,
                  'values': ProviderCredentialsCodec.fromLegacy(doc['entries'])
                });
              }
            }
          }
          continue;
        }
        final doc = jsonDecode(utf8.decode(bytes));
        if (doc is! _Values ||
            doc['version'] != 1 ||
            doc['device'] != id ||
            doc['generation'] is! String ||
            doc['entries'] is! Map) {
          throw _invalid;
        }
        if (doc['generation'] != generation) {
          continue;
        }
        if (doc['name'] case String name) names[id] = name;
        _parse(g, doc['entries']).forEach(add);
      }
    }
    final modern = incoming.keys.toSet();
    for (final doc in older) {
      for (final e in (doc['values'] as _Values).entries) {
        if (prior.containsKey(e.key) || modern.contains(e.key)) {
          continue;
        }
        add(
            e.key,
            ThoughtVersions.initial(
                HlcTimestamp(wallTimeMs: 1, counter: 1, nodeId: doc['id']),
                _text(e.value)));
      }
    }
    final books = g == _books
        ? await BookSettingsCodec.verifiedBooks(db,
            local: _local(), remoteBookKeys: {...prior.keys, ...incoming.keys})
        : <int, String>{};
    final localName = await store.getOrCreateDeviceName();
    final history = g == _credentials
        ? await ProviderSettingsSync.credentialHistory(store)
        : null;
    await source.checkCurrent(client);
    _check();
    if (history != null) ProviderCredentialsCodec.migrateLocal();
    final local = _local();
    final current = _encode(g, books);
    final before = Map<String, dynamic>.of(current);
    history?.protectRemovals(
        current, incoming.keys.where((k) => !prior.containsKey(k)),
        emptyList: local['aiProviders'] == '[]');
    final keyAccess = g.service && access.includeServiceKeys;
    final granting = keyAccess && same && prev['keyAccess'] != true;
    final revoking = g.service && !keyAccess && prev['keyAccess'] == true;
    final last = (same ? prev[revoking ? 'publicObserved' : 'observed'] : null)
            as Map? ??
        {};
    final result = <String, ThoughtVersions>{};
    final remote = <String, dynamic>{};
    final missing = <String>{};
    if (follower && incoming.isEmpty && !names.containsKey(primary)) {
      missing.add(g.name);
    }
    for (final key in {...prior.keys, ...current.keys, ...incoming.keys}) {
      if (g == _books && !books.containsValue(key)) {
        final inherited = incoming[key];
        if (inherited != null && !inherited.deleted) missing.add(key);
        if (prior[key] != null) result[key] = prior[key]!;
        continue;
      }
      final val = _text(current[key]);
      final observed = _hash(val ?? 'null');
      var v = prior[key];
      final other = incoming[key];
      if (follower) {
        // No local edits travel back to a source. Missing source data means
        // keep the current local value until this source publishes a copy.
        if (other == null) {
          continue;
        }
        v = other;
      } else {
        // An empty local credential at first authorization is absence, not
        // a request to erase an existing key. Distinct local keys must be
        // reviewed even if the public fields were already synchronized.
        final item = current[key];
        final public = keyAccess && item is Map
            ? g.sanitize({key: item})[key] as Map?
            : null;
        final hasKeys = public != null &&
            (item as Map)
                .keys
                .any((k) => !public.containsKey(k) && item[k] != '');
        if (public != null &&
            (v == null || granting) &&
            other != null &&
            _text(g.sanitize({key: _value(other.visible)})[key]) ==
                _text(public)) {
          if (hasKeys && val != other.visible) {
            v = other.visible == _text(public) && !other.pending
                ? other.write(clock.tick(), val)
                : ThoughtVersions.initial(clock.tick(), val);
          } else {
            v = other;
          }
        } else if (v == null && current.containsKey(key)) {
          v = ThoughtVersions.initial(clock.tick(), val);
        } else if (v != null &&
            (last[key] != observed || primary == device && v.pending)) {
          // A further edit during review supersedes only our own head.
          if (v.pending && primary == null) {
            final fresh = ThoughtVersions.initial(clock.tick(), val);
            final raw = v.toJson();
            final heads = raw['heads'] as Map;
            final seen = raw['seen'] as List;
            for (final stamp in v.ordered.where((s) => s.nodeId == device)) {
              heads.remove(stamp.encode());
              seen.add(stamp.encode());
            }
            heads.addAll(fresh.toJson()['heads'] as Map);
            v = ThoughtVersions.fromJson(raw);
          } else {
            v = v.write(clock.tick(), val);
          }
        }
        if (other != null) v = _merge(g, key, v, other);
      }
      if (v == null) {
        continue;
      }
      result[key] = v;
      if (!v.pending) remote[key] = _value(v.visible);
    }
    final changes = Map<String, dynamic>.of(remote);
    if (!follower) {
      changes.removeWhere((key, value) => _text(current[key]) == _text(value));
    }
    if (g == PreferenceGroup.ai || g == PreferenceGroup.translation) {
      _decode(g, remote, local, books, missing);
    }
    final patch = _decode(g, changes, local, books, missing);
    patch.removeWhere((k, v) => jsonEncode(local[k]) == jsonEncode(v));
    final connections =
        g == _credentials ? _changedConnections(remote) : <String, dynamic>{};
    var after = current;
    if (patch.isNotEmpty || connections.isNotEmpty) {
      await apply(patch.keys.toSet(), () async {
        _check();
        if (!SettingsSource.mapEqualsByValue(before, _encode(g, books))) {
          throw StateError('Preference changed');
        }
        final saving = Prefs().applyPreferencePatch(patch,
            scope: access.scope!, connections: connections);
        // SharedPreferences has updated its in-memory snapshot here. A later
        // user edit during disk IO must count as a new edit next time.
        after = _encode(g, books);
        await saving;
      });
      applied();
    }
    _check();
    final entries = _snapshot(result);
    final redacted = keyAccess ? g.sanitize(after) : const {};
    final state = <String, dynamic>{
      'entries': entries,
      'generation': generation,
      if (g.service) 'keyAccess': keyAccess,
      if (keyAccess)
        'publicObserved': {
          for (final k in result.keys) k: _hash(_text(redacted[k]) ?? 'null')
        },
      'observed': {
        for (final k in result.keys) k: _hash(_text(after[k]) ?? 'null')
      },
      'missing': missing.toList(),
      'names': {...?(prev['names'] as Map?), ...names, device: localName},
      'follower': follower,
    };
    await store.saveClock(clock);
    // Persist heads before PUT, then acknowledge that exact document. A
    // dropped response repeats the same bytes rather than manufacturing edits.
    await store.setKv(_stateKey(g), jsonEncode(state));
    await history?.saveCredentialCounts(store,
        incoming: incoming,
        before: current,
        after: after,
        legacy: older.map((d) => d['values'] as _Values));
    if (follower) return;
    final wire = jsonEncode({
      'version': 1,
      'device': device,
      'name': localName,
      'generation': generation,
      'entries': entries
    });
    final digest = _hash(wire);
    if (await store.getKv('preference.sent.${g.name}') != digest) {
      await source.checkCurrent(client);
      _check();
      await client.writeBytesAtomic(
          _path(device, g), Uint8List.fromList(utf8.encode(wire)));
      uploaded();
      await store.setKv('preference.sent.${g.name}', digest);
    }
  }

  _Values _changedConnections(_Values data) {
    final prefs = Prefs();
    return {
      for (final e in data.entries)
        if ((e.value == null) !=
            (e.key.startsWith('provider.')
                    ? prefs.removedAiProviders
                    : prefs.removedTranslationServices)
                .contains(e.key.substring(e.key.indexOf('.') + 1)))
          e.key: e.value
    };
  }

  _Values _decode(PreferenceGroup group, _Values data, _Values local,
          Map<int, String> books, Set<String> missing) =>
      switch (group) {
        PreferenceGroup.narration ||
        PreferenceGroup.search =>
          ServiceSettingsCodec.decode(data, local,
              narration: group == PreferenceGroup.narration,
              includeKeys: access.includeServiceKeys),
        _credentials => ProviderCredentialsCodec.decode(data, local),
        _books => BookSettingsCodec.decode(data, local, books),
        _ => WorkPreferencesCodec.decode(group.name, data, local,
            unavailable: missing,
            removedTranslations: Prefs().removedTranslationServices),
      };

  // Keep the summary short: server host only, never a path, query, key,
  // prompt, OCR text, token or full credential object.
  String _description(PreferenceGroup g, String key, dynamic value) {
    if (value == null) return '∅';
    if (value is Map) {
      final uri =
          Uri.tryParse((value['url'] ?? value['api_url'] ?? '').toString());
      final target = uri?.host.isNotEmpty == true ? uri!.host : '';
      final fields = [
        target,
        if (value['region'] != null) value['region'],
        if (value['voice'] != null) value['voice']
      ];
      if (g.service || g == _credentials) {
        final keyPresent = const [
          'apiKey',
          'apiKeys',
          'key',
          'accessKeySecret',
          'api_key'
        ].any((k) => value[k]?.isNotEmpty == true);
        return [...fields.where((v) => v != ''), if (keyPresent) '🔑']
            .join(' · ');
      }
    }
    if (value is bool || value is num) return value.toString();
    if (value is String &&
        const {
          'ttsService',
          'translateService',
          'translateFrom',
          'translateTo',
          'fullTextTranslateService',
          'pageTurnMode',
          'comicDefaultMode',
          'notesLayout',
          'sortField',
          'sortOrder'
        }.contains(key)) return value;
    return '';
  }

  Future<List<PreferenceIssue>> pending(
      {required Future<Database> Function() database,
      required Future<void> Function(Future<void> Function()) guard}) async {
    if (access.active.isEmpty ||
        !Prefs().webdavStatus ||
        !Prefs().syncV2Enabled) return [];
    final issues = <PreferenceIssue>[];
    final generation = await SettingsSource.cachedGeneration(store);
    for (final g in access.active) {
      final state = await _state(g);
      if (state['follower'] == true && !access.follows(g)) {
        continue;
      }
      final epoch = g == _credentials ? '' : generation;
      if (await store.getKv('preference.failed.${g.name}') == epoch) {
        issues
            .add(PreferenceIssue(g, '', const [], (_) async {}, failed: true));
        continue;
      }
      if (state.isEmpty || state['generation'] != epoch) {
        continue;
      }
      final names = state['names'] as Map;
      final entries = _parse(g, state['entries']);
      for (final key in state['missing'] as List) {
        issues.add(PreferenceIssue(g, key, const [], (_) async {}));
      }
      if (state['follower'] == true) {
        continue;
      }
      for (final MapEntry(:key, :value) in entries.entries) {
        if (!value.pending) {
          continue;
        }
        final stamps = value.ordered;
        final options = [
          for (final stamp in stamps)
            [
              names[stamp.nodeId] ?? stamp.nodeId,
              stamp.nodeId.length > 6
                  ? stamp.nodeId.substring(stamp.nodeId.length - 6)
                  : stamp.nodeId,
              _description(g, key, _value(value.heads[stamp]))
            ].where((e) => e != '').join(' · ')
        ];
        issues.add(PreferenceIssue(
            g,
            key,
            options,
            (index) => guard(() async {
                  _check();
                  final choice = value.heads[stamps[index]];
                  final books = g == _books
                      ? await BookSettingsCodec.verifiedBooks(await database(),
                          local: _local(), remoteBookKeys: {key})
                      : <int, String>{};
                  final clock = await store.loadClock();
                  final latest = await _state(g);
                  _check();
                  if (g != _credentials &&
                          state['generation'] !=
                              await SettingsSource.cachedGeneration(store) ||
                      jsonEncode(latest) != jsonEncode(state) ||
                      g == _books && !books.containsValue(key) ||
                      _hash(_text(_encode(g, books)[key]) ?? 'null') !=
                          state['observed'][key]) {
                    throw StateError('Preference changed');
                  }
                  final data = {key: _value(choice)};
                  final missing = <String>{};
                  final patch = _decode(g, data, _local(), books, missing);
                  await Prefs().applyPreferencePatch(patch,
                      scope: access.scope!,
                      connections: g == _credentials ? data : {});
                  _check();
                  clock.observe(stamps.first);
                  latest['entries'][key] =
                      value.write(clock.tick(), choice).toJson();
                  latest['observed'][key] =
                      _hash(_text(_encode(g, books)[key]) ?? 'null');
                  if (g.service && access.includeServiceKeys) {
                    final public = g.sanitize(_encode(g, books));
                    latest['publicObserved'][key] =
                        _hash(_text(public[key]) ?? 'null');
                  }
                  latest['missing'] = [
                    ...latest['missing'] as List,
                    ...missing
                  ];
                  await store.saveClock(clock);
                  await store.setKv(_stateKey(g), jsonEncode(latest));
                  SyncDirtyTracker.instance
                      .markSettingsDirty(scheduleDebouncedSync: true);
                })));
      }
    }
    if (access.scope != Prefs().syncAccountScope) return [];
    return issues;
  }
}
