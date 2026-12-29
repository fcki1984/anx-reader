import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/cloud/reading_assets.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:path/path.dart' as p;
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'book_preference_review.dart';
import 'book_settings_codec.dart';
import 'hlc.dart';
import 'preference_groups.dart';
import 'provider_settings_sync.dart';
import 'service_settings_codec.dart';
import 'sync_dirty_tracker.dart';
import 'sync_meta_store.dart';
import 'sync_v2_report.dart';
import 'thought_versions.dart';
import 'work_preferences_codec.dart';

typedef _Values = Map<String, dynamic>;
typedef _Versions = Map<String, ThoughtVersions>;

class PreferenceIssue {
  PreferenceIssue(this.group, this.field, this.options, this.resolve,
      {this.failed = false,
      this.book,
      this.details = const [],
      this.localOptions = const {}});
  final BookPreferenceReview? book;
  final List<Map<String, Object>> details;
  final Set<int> localOptions;
  bool get waiting => book?.reason == BookReviewReason.waiting;
  bool get conflict => options.isNotEmpty;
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
String _cloudGroupKey(PreferenceGroup g) => 'group_${g.name}';

bool _mapEqualsByValue(Map<String, dynamic> a, Map<String, dynamic> b) {
  if (a.length != b.length) return false;
  for (final e in a.entries) {
    if (!b.containsKey(e.key) || jsonEncode(e.value) != jsonEncode(b[e.key])) {
      return false;
    }
  }
  return true;
}

/// Syncs opted-in [PreferenceGroup] registers through Anx Cloud
/// `/api/sync/preferences/group_<name>` using [ThoughtVersions] CRDT merge.
class PreferenceSync {
  PreferenceSync(this.store, this.access);
  final SyncMetaStore store;
  final PreferenceAccess access;
  static const _invalid = FormatException('Invalid settings group');
  static final _id = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
  static const _credentials = PreferenceGroup.credentials;
  static const _books = PreferenceGroup.books;
  static const _serviceGroups = {
    PreferenceGroup.ai: ['ai', 'mineru'],
    PreferenceGroup.translation: ['translate'],
    PreferenceGroup.narration: ['tts'],
    PreferenceGroup.search: ['search'],
  };

  // The cloud service catalog is authoritative for the effective destination.
  // Older device preferences can refer to a different provider ID, which has
  // no API key on a new installation. Preserve these registers untouched for a
  // device using its own provider. They must not shadow the cloud catalog.
  bool _managed(PreferenceGroup g, String key) {
    final service = _serviceGroups[g]?.first;
    if (service == null ||
        (!CloudServiceProfile.deviceOnly(service) &&
            CloudServiceProfile.selected(service) == null)) {
      return false;
    }
    return switch (g) {
      PreferenceGroup.ai => key.startsWith('aiRoute_') ||
          key.startsWith(aiDefaultModelPrefix) ||
          key.startsWith('aiEffort_') ||
          const {
            'selectedAiService',
            'aiTranslateProviderId',
            'aiVisionProviderId',
            'aiVisionServiceId',
            'aiTranslateServiceId'
          }.contains(key),
      PreferenceGroup.translation => const {
          'translateService',
          'fullTextTranslateService',
          'translationServices'
        }.contains(key),
      PreferenceGroup.narration => key != 'ttsRate' && key != 'ttsPitch',
      PreferenceGroup.search => true,
      _ => false,
    };
  }

  void _check() {
    final current = PreferenceAccess.current();
    if (access.scope == null ||
        access.scope != store.accountScope ||
        current.scope != access.scope ||
        !setEquals(access.grants, current.grants) ||
        !Prefs().cloudSyncEnabled) {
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
      final raw = item.value;
      if (raw is! Map) continue;
      final rawHeads = raw['heads'];
      if (rawHeads is! Map) continue;
      final clean = <String, String?>{};
      for (final head in rawHeads.entries) {
        final v = group.sanitize({key: _value(head.value as String?)},
            includeKeys: access.includeServiceKeys);
        if (!v.containsKey(key)) continue;
        clean[head.key as String] = _text(v[key]);
      }
      if (clean.isEmpty) continue;
      final register =
          ThoughtVersions.fromJson({'heads': clean, 'seen': raw['seen'] ?? []});
      if ([...register.heads.keys, ...register.seen.values]
          .any((s) => !_id.hasMatch(s.nodeId) || s.wallTimeMs <= 0)) {
        throw _invalid;
      }
      all[key] = register;
    }
    return all;
  }

  ThoughtVersions _merge(
      PreferenceGroup g, String key, ThoughtVersions? a, ThoughtVersions b) {
    if (a == null) return b;
    final combined = a.merge(b);
    if (!g.service || !access.includeServiceKeys) return combined;
    Map<String, dynamic>? updated;
    for (final stamp in combined.heads.keys) {
      final left = a.heads[stamp], right = b.heads[stamp];
      if (left == null || right == null || left == right) continue;
      String? redact(String text) =>
          _text(g.sanitize({key: _value(text)})[key]);
      final full = redact(left) == right
          ? left
          : redact(right) == left
              ? right
              : null;
      if (full == null || full == combined.heads[stamp]) continue;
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
    required CloudSyncClient client,
    required HlcClock clock,
    required String device,
    required Database database,
    required void Function() onUploaded,
    required void Function() onApplied,
    void Function(String)? onAssetConflict,
    required Future<void> Function(
            Set<String> keys, Future<void> Function() write)
        apply,
  }) async {
    _check();
    Object? failure;
    // This path is skipped by progress-only syncs. A services edit increments
    // the library cursor, so a change made after login also reaches this path.
    final services = {
      for (final entry in _serviceGroups.entries)
        if (access.enabled(entry.key)) ...entry.value,
    };
    if (services.isNotEmpty && LibraryWorkspace.owns(client.config)) {
      try {
        final updated = await CloudServiceProfile.reconcile(
            enabled: services,
            current: () {
              _check();
              return LibraryWorkspace.owns(client.config);
            });
        if (updated.isNotEmpty) onApplied();
      } on CloudServiceException catch (error) {
        if (error.statusCode == 401 || error.statusCode == 403) {
          rethrow;
        }
        failure = error;
      } catch (error) {
        _check();
        failure = error;
      }
    }
    for (final group in [
      if (access.enabled(_credentials)) _credentials,
      ...access.active.where((g) => g != _credentials),
    ]) {
      _check();
      final errorKey = 'preference.failed.${group.name}';
      try {
        if (group == PreferenceGroup.reading && documentPath.isNotEmpty) {
          if (p.basename(documentPath) != LibraryWorkspace.scope ||
              p.basename(p.dirname(documentPath)) != 'anx-cloud' ||
              !LibraryWorkspace.owns(client.config)) {
            throw StateError('Reading assets outside current cloud workspace');
          }
          await ReadingAssets(client, store, documentPath, _check)
              .sync(onUploaded, onApplied, onAssetConflict);
          _check();
        }
        await _syncGroup(
          group,
          client,
          clock,
          device,
          database,
          onUploaded,
          onApplied,
          apply,
        );
        if (await store.getKv(errorKey) != null) {
          await store.setKv(errorKey, null);
        }
      } catch (e) {
        _check();
        await store.setKv(errorKey, '1');
        if (SyncFailure.classify(e) == SyncFailure.access) rethrow;
        failure ??= e is FormatException || e is TypeError ? _invalid : e;
      }
    }
    if (failure != null) throw failure;
  }

  /// Complete only the settings deferred for a successful, explicit book
  /// download. Do not fetch other modules, publish a subset, or treat other
  /// books as deleted. A previous client may have saved only the missing keys.
  Future<bool> applyDownloaded({
    required CloudSyncClient client,
    required Database database,
    required Set<String> keys,
    required void Function() checkSession,
    required Future<void> Function(Set<String>, Future<void> Function()) apply,
  }) async {
    if (!access.enabled(_books) || keys.isEmpty) return false;
    _check();
    final state = await _state(_books);
    final selected = (state['missing'] as List? ?? const [])
        .whereType<String>()
        .where(keys.contains)
        .toSet();
    if (selected.isEmpty) return false;
    checkSession();
    await _syncGroup(_books, client, await store.loadClock(),
        await store.getOrCreateDeviceId(), database, () {}, () {}, apply,
        downloaded: selected, checkSession: checkSession);
    return true;
  }

  Future<void> _syncGroup(
    PreferenceGroup g,
    CloudSyncClient client,
    HlcClock clock,
    String device,
    Database db,
    void Function() uploaded,
    void Function() applied,
    Future<void> Function(Set<String>, Future<void> Function()) apply, {
    Set<String>? downloaded,
    void Function()? checkSession,
  }) async {
    final prev = await _state(g);
    final prior = prev['entries'] is Map
        ? _parse(g, prev['entries'] as Map)
        : <String, ThoughtVersions>{};

    final incoming = <String, ThoughtVersions>{};
    final names = <String, String>{};
    void add(String key, ThoughtVersions other) {
      for (final stamp in [...other.heads.keys, ...other.seen.values]) {
        clock.observe(stamp);
      }
      incoming[key] = _merge(g, key, incoming[key], other);
    }

    final deferred = Map<String, dynamic>.from(prev['deferred'] as Map? ?? {});
    final remotePayload =
        downloaded != null && downloaded.every(deferred.containsKey)
            ? {
                'entries': {for (final k in downloaded) k: deferred[k]}
              }
            : (await client.getPreferenceGroup(_cloudGroupKey(g)))['payload'];
    if (remotePayload is Map && remotePayload['entries'] is Map) {
      if (remotePayload['names'] is Map) {
        for (final e in (remotePayload['names'] as Map).entries) {
          names[e.key.toString()] = e.value.toString();
        }
      }
      _parse(g, remotePayload['entries'] as Map).forEach(add);
    }

    final books = g == _books
        ? await BookSettingsCodec.verifiedBooks(db,
            local: downloaded == null ? _local() : const {},
            remoteBookKeys: downloaded ?? {...prior.keys, ...incoming.keys})
        : <int, String>{};
    final localName = await store.getOrCreateDeviceName();
    final history = g == _credentials
        ? await ProviderSettingsSync.credentialHistory(store)
        : null;
    _check();
    checkSession?.call();
    if (history != null) ProviderCredentialsCodec.migrateLocal();

    final local = _local();
    final current = _encode(g, books);
    final before = Map<String, dynamic>.of(current);
    history?.protectRemovals(
      current,
      incoming.keys.where((k) => !prior.containsKey(k)),
      emptyList: local['aiProviders'] == '[]',
    );
    final keyAccess = g.service && access.includeServiceKeys;
    final granting = keyAccess && prev['keyAccess'] != true;
    final revoking = g.service && !keyAccess && prev['keyAccess'] == true;
    final last = (prev[revoking ? 'publicObserved' : 'observed']) as Map? ?? {};
    final result = <String, ThoughtVersions>{};
    final remote = <String, dynamic>{};
    final missing = <String>{};
    if (downloaded == null) {
      deferred.clear();
    } else {
      result.addAll(prior);
      missing.addAll((prev['missing'] as List).cast<String>());
      missing.removeAll(downloaded);
      deferred.removeWhere((key, _) => downloaded.contains(key));
    }

    for (final key
        in downloaded ?? {...prior.keys, ...current.keys, ...incoming.keys}) {
      if (_managed(g, key)) {
        // A dormant legacy register is never a source of truth. In particular
        // don't recreate a server-side deletion by echoing the previous pull.
        final existing = incoming[key];
        if (existing != null) result[key] = existing;
        continue;
      }
      if (g == _books && !books.containsValue(key)) {
        final inherited = incoming[key];
        if (inherited != null && !inherited.deleted) {
          missing.add(key);
          // Keep the sanitized register in this library only, separate from
          // publishable entries until the on-demand original is verified.
          deferred[key] = inherited.toJson();
        }
        if (prior[key] != null) result[key] = prior[key]!;
        continue;
      }
      final val = _text(current[key]);
      final observed = _hash(val ?? 'null');
      var v = prior[key];
      final other = incoming[key];

      final item = current[key];
      final public = keyAccess && item is Map
          ? g.sanitize({key: item})[key] as Map?
          : null;
      final hasKeys = public != null &&
          (item as Map)
              .keys
              .any((k) => !public.containsKey(k) && item[k] != '');
      if (prev.isEmpty && other != null) {
        // The freshly opened cloud workspace contains only device defaults.
        v = other;
      } else if (public != null &&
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
      } else if (v != null && last[key] != observed) {
        if (v.pending) {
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
      if (v == null) continue;
      result[key] = v;
      if (!v.pending) {
        remote[key] = _value(v.visible);
      } else if (g == PreferenceGroup.reading &&
          key == 'epubIsolatedExercises') {
        // Keep both versions for review. A conflict cannot keep a local grant
        // active after a different device has revoked it.
        remote[key] = false;
      }
    }

    final changes = Map<String, dynamic>.of(remote)
      ..removeWhere((key, value) => _text(current[key]) == _text(value));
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
        checkSession?.call();
        if (!_mapEqualsByValue(before, _encode(g, books))) {
          throw StateError('Preference changed');
        }
        final saving = Prefs().applyPreferencePatch(patch,
            scope: access.scope!, connections: connections);
        after = _encode(g, books);
        await saving;
      });
      applied();
    }
    _check();

    final entries = _snapshot(result);
    final redacted = keyAccess ? g.sanitize(after) : const {};
    final mergedNames = <String, String>{
      ...?((prev['names'] as Map?)
          ?.map((k, v) => MapEntry(k.toString(), v.toString()))),
      ...names,
      device: localName,
    };
    final state = <String, dynamic>{
      'entries': entries,
      if (g.service) 'keyAccess': keyAccess,
      if (keyAccess)
        'publicObserved': {
          for (final k in result.keys) k: _hash(_text(redacted[k]) ?? 'null')
        },
      'observed': {
        for (final k in result.keys)
          k: g == _books && !books.containsValue(k)
              ? last[k] ?? _hash('null')
              : _hash(_text(after[k]) ?? 'null')
      },
      'missing': missing.toList(),
      if (deferred.isNotEmpty) 'deferred': deferred,
      'names': mergedNames,
    };
    checkSession?.call();
    await store.saveClock(clock);
    await store.setKv(_stateKey(g), jsonEncode(state));
    if (downloaded != null) return;
    await history?.saveCredentialCounts(
      store,
      incoming: incoming,
      before: current,
      after: after,
      legacy: const [],
    );

    final wire = {
      'version': 1,
      'device': device,
      'names': mergedNames,
      'entries': entries,
    };
    // A read-only first pull must not replace the remote register with an
    // empty device snapshot or echo its contents with a different name.
    final digest = _hash(jsonEncode(wire));
    final sentKey = 'preference.sent.${g.name}';
    if (entries.isEmpty || _mapEqualsByValue(entries, _snapshot(incoming))) {
      await store.setKv(sentKey, digest);
      return;
    }
    if (await store.getKv(sentKey) != digest) {
      _check();
      await client.putPreferenceGroup(
        _cloudGroupKey(g),
        wire,
        clock.current.encode(),
      );
      uploaded();
      await store.setKv(sentKey, digest);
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

  // Display only fields that have passed their typed codec. Never send
  // serialized preferences, private prompts, credentials or paths to the UI.
  Map<String, Object> _details(PreferenceGroup g, String key, dynamic value) {
    if (value == null) return const {'reset': true};
    final result = <String, Object>{};
    if (g == _books) {
      for (final kind in ['comic', 'pdf', 'epub']) {
        final fields = value[kind];
        if (fields is Map) {
          for (final field in fields.entries) {
            result['$kind.${field.key}'] = field.value as Object;
          }
        }
      }
    } else if (key == 'readStyle' || key == 'pdfConfig') {
      final fields = jsonDecode(value as String) as Map;
      for (final field in fields.entries) {
        if (key == 'pdfConfig' || field.value is num) {
          result['${key == 'pdfConfig' ? 'pdf' : 'style'}.${field.key}'] =
              field.value as Object;
        }
      }
    } else if (key.startsWith('aiRoute_') && value != '') {
      result['model'] = jsonDecode(value as String)['model'] as String;
    }
    return result;
  }

  String _description(PreferenceGroup g, String key, dynamic value) {
    if (value == null) return '';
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
    if (value is String && key.startsWith(aiDefaultModelPrefix)) return value;
    if (value is String &&
        const {
          'ttsService',
          'translateService',
          'translateFrom',
          'translateTo',
          'fullTextTranslateService',
          'pageTurnMode',
          'comicDefaultMode',
          'comicDefaultLayout',
          'writingMode',
          'pageTurnStyle',
          'textAlignment',
          'notesViewSortField',
          'notesViewSortDirection',
          'notesExportSortField',
          'notesExportSortDirection',
          'notesLayout',
          'sortField',
          'sortOrder'
        }.contains(key)) {
      return value;
    }
    return '';
  }

  Future<List<PreferenceIssue>> pending({
    required Future<Database> Function() database,
    required Future<void> Function(Future<void> Function()) guard,
  }) async {
    if (access.active.isEmpty || !Prefs().cloudSyncEnabled) return [];
    final issues = <PreferenceIssue>[];
    for (final g in access.active) {
      final state = await _state(g);
      if (await store.getKv('preference.failed.${g.name}') != null) {
        issues
            .add(PreferenceIssue(g, '', const [], (_) async {}, failed: true));
        continue;
      }
      if (state.isEmpty || state['entries'] is! Map) continue;
      final names = (state['names'] as Map?) ?? const {};
      final entries = _parse(g, state['entries'] as Map);
      final missing =
          (state['missing'] as List? ?? const []).whereType<String>().toSet();
      final conflicts =
          entries.keys.where((key) => entries[key]!.pending).toSet();
      final keys = {...missing, ...conflicts};
      if (keys.isEmpty) continue;
      final device = await store.getKv('device_id');
      final books = g == _books
          ? await BookPreferenceReview.lookup(
              await database(), store, keys, missing)
          : const <String, BookPreferenceReview>{};
      // A book may have been deleted or duplicated since the last sync.
      // Keep its conflict intact but direct the user to the edition first.
      missing.addAll(books.keys.where((key) => books[key]!.reason != null));
      final deferred = g == _books && state['deferred'] is Map
          ? _parse(g, state['deferred'] as Map)
          : const <String, ThoughtVersions>{};
      for (final key in missing) {
        if (_managed(g, key)) continue;
        final register = deferred[key] ?? entries[key];
        issues.add(PreferenceIssue(g, key, const [], (_) async {},
            book: books[key],
            details: [
              if (register != null && !register.pending)
                _details(g, key, _value(register.visible)),
            ]));
      }
      for (final MapEntry(:key, :value) in entries.entries) {
        if (_managed(g, key)) continue;
        if (!value.pending || missing.contains(key)) continue;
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
            if (jsonEncode(latest) != jsonEncode(state) ||
                g == _books && !books.containsValue(key) ||
                _hash(_text(_encode(g, books)[key]) ?? 'null') !=
                    state['observed'][key]) {
              throw StateError('Preference changed');
            }
            final data = {key: _value(choice)};
            final missing = <String>{};
            final patch = _decode(g, data, _local(), books, missing);
            await Prefs().applyPreferencePatch(
              patch,
              scope: access.scope!,
              connections: g == _credentials ? data : {},
            );
            _check();
            clock.observe(stamps.first);
            latest['entries'][key] = value.write(clock.tick(), choice).toJson();
            latest['observed'][key] =
                _hash(_text(_encode(g, books)[key]) ?? 'null');
            if (g.service && access.includeServiceKeys) {
              final public = g.sanitize(_encode(g, books));
              latest['publicObserved'][key] =
                  _hash(_text(public[key]) ?? 'null');
            }
            latest['missing'] = [...latest['missing'] as List, ...missing];
            await store.saveClock(clock);
            await store.setKv(_stateKey(g), jsonEncode(latest));
            SyncDirtyTracker.instance
                .markSettingsDirty(scheduleDebouncedSync: true);
          }),
          book: books[key],
          localOptions: {
            for (final (i, stamp) in stamps.indexed)
              if (stamp.nodeId == device) i,
          },
          details: [
            for (final stamp in stamps)
              _details(g, key, _value(value.heads[stamp])),
          ],
        ));
      }
    }
    if (access.scope != Prefs().syncAccountScope || !Prefs().cloudSyncEnabled) {
      return [];
    }
    return issues;
  }
}
