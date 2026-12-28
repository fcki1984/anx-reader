import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/cloud_task_preferences.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/network/certificate_trust.dart';
import 'package:anx_sync_core/pdf_mineru.dart';
import 'package:crypto/crypto.dart';
import 'package:collection/collection.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import 'cloud_sync_client.dart';
import 'library_workspace.dart';

class CloudServiceException implements Exception {
  const CloudServiceException(this.code, [this.statusCode]);
  final String code;
  final int? statusCode;
  @override
  String toString() => 'CloudServiceException($code)';
}

const _unavailable = CloudServiceException('unavailable');
const _denied = CloudServiceException('unconfirmed_service');
const _changed = CloudServiceException('services_changed', 409);

typedef CloudServiceConfig = Map<String, dynamic>;

/// The preview is never persisted. Accessors return a copy so callers cannot
/// change the destination between displaying it and confirming it.
class CloudServicePreview {
  CloudServicePreview._(this._session, this.revision, this._groups);
  final int _session;
  final int revision;
  final CloudServiceConfig _groups;
  bool get isCurrent =>
      _session == CloudServiceProfile._session &&
      revision == CloudServiceProfile._latestRevision;
  CloudServiceConfig? group(String name) =>
      jsonDecode(jsonEncode(_groups[name])) as CloudServiceConfig?;

  bool matches(String name, CloudServiceConfig confirmed) {
    final current = group(name);
    current?.remove('revision');
    return const DeepCollectionEquality().equals(
      current,
      {...confirmed}..remove('revision'),
    );
  }
}

/// Only public destinations and per-device choices live in this workspace.
/// Logout, pause and withdrawal retain the last destination so an old operation
/// cannot silently fall back to a different local provider.
abstract final class CloudServiceProfile {
  static const groups = ['ai', 'translate', 'tts', 'search', 'mineru'];
  static const _key = 'localSyncAccount.cloudServices.v1';
  static final changes = ValueNotifier<int>(0);
  static int _session = 0;
  static int _latestRevision = 0;
  static bool _accessLost = false;

  /// Keep old service choices visible but stop in-flight transfers on SSE revocation.
  static void accessLost() {
    if (!LibraryWorkspace.cloud) return;
    _watchSession();
    _accessLost = true;
    _session++;
    _clearSearch(_read().keys.toSet());
    changes.value++;
  }

  static bool get connected =>
      LibraryWorkspace.cloud &&
      !LibraryWorkspace.transferBlocked &&
      Prefs().cloudSyncEnabled &&
      !_accessLost &&
      (Prefs().cloudSyncConfig['token'] as String? ?? '').isNotEmpty;

  static bool available(String group) =>
      connected && selected(group) != null && !changed(group);

  static bool _watching = false;
  static (String?, String?, bool)? _current;
  static final _stale = <String>{};

  static void _checkSession() {
    final prefs = Prefs();
    final config = prefs.cloudSyncConfig;
    final next = (
      LibraryWorkspace.scope,
      config['token'] as String?,
      prefs.cloudSyncEnabled && !LibraryWorkspace.switching
    );
    if (_current == next) return;
    final first = _current == null;
    if (_current?.$1 != next.$1 || _current?.$2 != next.$2) _accessLost = false;
    _current = next;
    _session++;
    _latestRevision = 0;
    if (!first) {
      _clearSearch(_read().keys.toSet());
      changes.value++;
    }
  }

  static void _watchSession() {
    if (!_watching) {
      Prefs().addListener(_checkSession);
      LibraryWorkspace.restartRequired.addListener(_checkSession);
      _watching = true;
    }
    _checkSession();
  }

  static int _connected() {
    if (!LibraryWorkspace.cloud || LibraryWorkspace.transferBlocked) {
      throw _unavailable;
    }
    _watchSession();
    if (!connected) throw _unavailable;
    return _session;
  }

  static CloudServiceConfig _read() {
    if (!LibraryWorkspace.cloud) return {};
    final raw = Prefs().prefs.getString(_key);
    if (raw == null) return {};
    if (!_watching) _watchSession();
    try {
      final entries = jsonDecode(raw);
      if (entries is CloudServiceConfig) return entries;
    } on FormatException {
      // A damaged record must never silently redirect a request.
    }
    throw _unavailable;
  }

  static bool deviceOnly(String group) => _read()[group]?['deviceOnly'] == true;

  static CloudServiceConfig? selected(String group) =>
      _read()[group]?['config'] as CloudServiceConfig?;
  static String? _scope(String group, dynamic row) {
    if (row?['config'] == null) return null;
    return '${LibraryWorkspace.scope}:${row["config"]["revision"]}:${row["nonce"]}:$group';
  }

  static String? scope(String group) => _scope(group, _read()[group]);

  static const ttsModeKey = 'localSyncAccount.cloudSpeechMode';

  // The endpoint is a device choice. The nonce still binds each synthesis
  // request to one voice, model, speed and set of instructions.
  static String? get ttsPreferenceScope {
    final config = selected('tts');
    if (config == null) return null;
    if (config['baseUrl'] == null) return scope('tts');
    return sha256.convert(utf8.encode(jsonEncode([
      LibraryWorkspace.scope,
      config['engine'],
      config['baseUrl'],
      config['destinationHash'],
    ]))).toString();
  }

  static String? get aiPreferenceScope {
    final row = _read()['ai'];
    return row?['preferenceScope'] as String? ?? _scope('ai', row);
  }

  // Memory extraction receipts do not authorize any future calls. Never
  // duplicate a potentially long history to rotate a model selection.
  static String? get aiReceiptScope =>
      _read()['ai']?['receiptScope'] as String? ?? aiPreferenceScope;

  static bool changed(String group) =>
      _read()[group]?['withdrawn'] == true || _stale.contains(scope(group));

  /// Follow services on a full sync, including the first sync after a previously
  /// empty library has been configured on the Web. Never import API keys or
  /// turn on automatic requests. A destination change invalidates bound jobs.
  static Future<Set<String>> reconcile(
      {required Set<String> enabled, required bool Function() current}) async {
    final initial = _read();
    final eligible = groups
        .where((name) =>
            enabled.contains(name) && initial[name]?['deviceOnly'] != true)
        .toSet();
    if (eligible.isEmpty || !current()) return const {};
    final view = await preview();
    if (!current() || _connected() != view._session) throw _unavailable;
    if (!view.isCurrent) throw _changed;
    final saved = _read();
    final updated = <String>{};
    for (final name in eligible) {
      final previous = saved[name];
      // The reader may have changed their choice while the GET was in flight.
      if (!const DeepCollectionEquality().equals(previous, initial[name])) {
        continue;
      }
      final previousConfig = previous?['config'] as CloudServiceConfig?;
      final value = view.group(name);
      if (value == null) {
        if (previousConfig == null || previous['withdrawn'] == true) continue;
        saved[name] = {
          'config': previousConfig,
          'withdrawn': true,
          'nonce': const Uuid().v4(),
        };
      } else {
        if (previousConfig != null &&
            !changed(name) &&
            view.matches(name, previousConfig)) {
          continue;
        }
        saved[name] = {'config': value, 'nonce': const Uuid().v4()};
      }
      updated.add(name);
    }
    if (updated.isNotEmpty) await _save(saved, updated);
    return updated;
  }

  static Future<CloudServicePreview> preview({CancelToken? cancelToken}) async {
    final session = _connected();
    final result = await CloudServiceClient._(session, '', '', const {})
        .get('/api/services/config', cancelToken: cancelToken);
    final revision = result['revision'];
    if (revision is! int || revision < 0) throw _unavailable;
    final groups = _publicGroups(result, revision);
    if (_connected() != session) throw _unavailable;
    // Both the settings page and background sync can read the catalog. A
    // delayed older response must not undo the newer selection or revocation.
    if (revision < _latestRevision) throw _changed;
    _latestRevision = revision;
    return CloudServicePreview._(session, revision, groups);
  }

  static Future<void> confirm(
      CloudServicePreview preview, Set<String> choices) async {
    if (_connected() != preview._session) throw _unavailable;
    if (!preview.isCurrent) throw _changed;
    final saved = _read();
    for (final name in choices) {
      final config = preview.group(name);
      if (config == null) throw _denied;
      saved[name] = {'config': config, 'nonce': const Uuid().v4()};
    }
    await _save(saved, choices);
  }

  static Future<void> disable(String group) async {
    if (!groups.contains(group) || !LibraryWorkspace.cloud) throw _denied;
    final saved = _read();
    if (saved[group]?['deviceOnly'] == true) return;
    saved[group] = {'deviceOnly': true};
    await _save(saved, {group});
  }

  static Future<void> resume(String group) async {
    if (!groups.contains(group) || !LibraryWorkspace.cloud) throw _denied;
    final saved = _read();
    if (saved[group]?['deviceOnly'] != true) return;
    saved.remove(group);
    await _save(saved, {group});
  }

  static Future<void> _save(
      CloudServiceConfig data, Set<String> choices) async {
    final prefs = Prefs().prefs;
    final writes = <Future<bool>>[];
    if (choices.contains('tts')) {
      // Upgrade the old nonce-bound setting before replacing its profile.
      // An unmatched nonce cannot grant access to the new destination.
      final old = scope('tts');
      final mode = prefs.get(ttsModeKey);
      if (old != null && (mode == '$old:system' || mode == '$old:cloud')) {
        final choice = mode == '$old:cloud' ? 'cloud' : 'system';
        writes.add(prefs.setString(ttsModeKey, '$ttsPreferenceScope:$choice'));
      }
    }
    if (choices.contains('ai')) {
      final previous = _read()['ai'], next = data['ai'];
      final oldScope = aiPreferenceScope, newScope = _scope('ai', next);
      if (oldScope != null && newScope != null) {
        next['receiptScope'] = aiReceiptScope;
        writes.addAll(CloudTaskPreferences.reconcile(
          prefs: prefs,
          oldScope: oldScope,
          newScope: newScope,
          before: previous['withdrawn'] == true ? null : previous['config'],
          after: next['withdrawn'] == true ? null : next['config'],
          nextRow: next,
        ));
      }
    }
    final write = data.isEmpty
        ? prefs.remove(_key)
        : prefs.setString(_key, jsonEncode(data));
    _clearSearch(choices);
    changes.value++;
    if ((await Future.wait([...writes, write])).contains(false)) {
      throw _unavailable;
    }
  }

  static CloudServiceClient client(String group) {
    final session = _connected();
    final choice = selected(group);
    final id = scope(group);
    if (choice == null || id == null || !groups.contains(group)) throw _denied;
    if (changed(group)) throw _changed;
    return CloudServiceClient._(session, group, id, choice);
  }

  static void _clearSearch(Set<String> choices) {
    if (choices.contains('ai')) SearchAgent.delegates.clearKind(web: false);
    if (choices.contains('ai') || choices.contains('search')) {
      SearchAgent.delegates.clearKind(web: true);
    }
  }

  static void _invalidate(String group, String id) {
    _stale.add(id);
    _clearSearch({group});
    changes.value++;
  }
}

class CloudServiceClient {
  CloudServiceClient._(this._session, this._group, this.scope, this._config);
  final int _session;
  final String _group;
  final String scope;
  final CloudServiceConfig _config;

  void _check() {
    if (CloudServiceProfile._connected() != _session) throw _unavailable;
    if (_group.isEmpty) return;
    if (CloudServiceProfile.scope(_group) != scope) throw _denied;
    if (CloudServiceProfile.changed(_group)) throw _changed;
  }

  Future<CloudServiceConfig> get(String path,
          {CancelToken? cancelToken}) async =>
      _json(await _request('GET', path, null, const {}, cancelToken));

  // One translation client can process multiple batches for a book. A
  // glossary change between batches must stop the original operation.
  final _translationScopes = <String, String>{};

  Future<CloudServiceConfig> post(String path, CloudServiceConfig body,
      {CancelToken? cancelToken}) async {
    _check();
    _allowedHeaders('POST', path, const {});
    final payload = {...body};
    int? revision;
    if (_group == 'translate') {
      revision = await _revision(cancelToken);
      final query = <String, String>{
        for (final name in ['bookKey', 'sourceLang', 'targetLang', 'usage'])
          if (payload[name] case String value when value.isNotEmpty)
            name: value,
      };
      final profile = await _json(await _request(
          'GET', '/api/translate/profile', null, const {}, cancelToken,
          query: query, revision: revision));
      final id = profile['scope'];
      final effective = payload['usage'] == 'selection'
          ? _config['selection'] as CloudServiceConfig? ?? _config
          : _config;
      final model = effective['effectiveModel'];
      if (id is! String ||
          id.isEmpty ||
          profile['available'] == false ||
          effective['provider'] != profile['provider'] ||
          (payload.containsKey('provider') &&
              payload['provider'] != profile['provider']) ||
          (model is String && model.isNotEmpty && model != profile['model']) ||
          (payload.containsKey('scope') && payload['scope'] != id) ||
          _translationScopes.putIfAbsent(jsonEncode(query), () => id) != id) {
        throw _changed;
      }
      payload['scope'] = id;
    }
    return _json(await _request('POST', path,
        Stream.value(utf8.encode(jsonEncode(payload))), const {}, cancelToken,
        revision: revision));
  }

  Future<Uint8List> bytes(String path, CloudServiceConfig body,
      {CancelToken? cancelToken}) async {
    if (_group != 'tts') throw _denied;
    final response = await _request('POST', path,
        Stream.value(utf8.encode(jsonEncode(body))), const {}, cancelToken);
    final bytes = await response.stream.toBytes();
    _check();
    return bytes;
  }

  Future<CloudServiceConfig> _json(http.StreamedResponse response) async {
    final bytes = await response.stream.toBytes();
    _check();
    try {
      final value = jsonDecode(utf8.decode(bytes));
      if (value is CloudServiceConfig) return value;
    } on FormatException {
      // Never include a service response in an exception.
    }
    throw const CloudServiceException('invalid_response');
  }

  Future<http.StreamedResponse> forward(
      String path, Stream<List<int>> data, Map<String, String> headers,
      {CancelToken? cancelToken}) async {
    if (_group != 'ai') throw _denied;
    return _request('POST', path, data, headers, cancelToken);
  }

  Stream<List<int>> stream(String path, CloudServiceConfig body,
      {CancelToken? cancelToken, Map<String, String>? headers}) {
    final cancel = CancelToken();
    if (cancelToken?.isCancelled == true) cancel.cancel();
    cancelToken?.whenCancel.then((_) => cancel.cancel());
    late StreamController<List<int>> controller;
    controller = StreamController(
        onListen: () async {
          try {
            final response = await forward(
                path,
                Stream.value(utf8.encode(jsonEncode(body))),
                headers ?? const {},
                cancelToken: cancel);
            await controller.addStream(response.stream);
          } catch (error) {
            if (!cancel.isCancelled || cancelToken?.isCancelled == true) {
              controller.addError(error);
            }
          } finally {
            await controller.close();
          }
        },
        onCancel: () => cancel.cancel());
    return controller.stream;
  }

  Map<String, String> _allowedHeaders(
      String method, String path, Map<String, String> headers) {
    if (switch ((_group, method, path)) {
      ('', 'GET', '/api/services/config') ||
      ('translate', 'GET', '/api/translate/profile') ||
      ('translate', 'POST', '/api/translate') ||
      ('mineru', 'POST', '/api/services/mineru/recognize') ||
      ('mineru', 'POST', '/api/pdf/mineru/test') ||
      ('tts', 'POST', '/api/tts/synthesize') ||
      ('search', 'POST', '/api/services/search') =>
        true,
      _ => false,
    }) {
      return const {};
    }
    if (_group != 'ai' || method != 'POST') throw _denied;
    final protocol = headers['x-anx-protocol'];
    final stream = headers['x-anx-stream'];
    final affinity = headers['x-anx-affinity'];
    final budget = headers['x-anx-output-mode'];
    if (!_protocols.contains(protocol) ||
        !{'0', '1'}.contains(stream) ||
        budget != null && !{'provider', 'task'}.contains(budget) ||
        affinity != null && !RegExp(r'^[a-f0-9]{64}$').hasMatch(affinity)) {
      throw _denied;
    }
    for (final provider in _config['providers'] as List) {
      if (provider['enabled'] != true ||
          path !=
              '/api/services/model/${Uri.encodeComponent(provider["id"])}') {
        continue;
      }
      for (final model in provider['models'] as List) {
        final encoded = base64Url.encode(utf8.encode(model));
        if (encoded == headers['x-anx-model'] &&
            (provider['modelProtocols'][model] ?? provider['protocol']) ==
                protocol) {
          return {
            'x-anx-model': encoded,
            'x-anx-protocol': protocol!,
            'x-anx-stream': stream!,
            if (budget != null) 'x-anx-output-mode': budget,
            if (affinity != null) 'x-anx-affinity': affinity
          };
        }
      }
    }
    throw _denied;
  }

  Future<int> _revision(CancelToken? cancelToken) async {
    // The version also advances when an unrelated service changes. Compare
    // this destination first, then let the server reject any intervening edit.
    final latest = await CloudServiceProfile.preview(cancelToken: cancelToken);
    _check();
    if (!latest.matches(_group, _config)) {
      CloudServiceProfile._invalidate(_group, scope);
      throw _changed;
    }
    return latest.revision;
  }

  Future<http.StreamedResponse> _request(
      String method,
      String path,
      Stream<List<int>>? data,
      Map<String, String> headers,
      CancelToken? cancelToken,
      {int? revision,
      Map<String, String>? query}) async {
    _check();
    final allowed = _allowedHeaders(method, path, headers);
    if (_group.isNotEmpty) revision ??= await _revision(cancelToken);
    _check();
    final auth = Prefs().cloudSyncConfig;
    final base = CloudSyncClient.normalizeBaseUrl(auth['url']);
    final io = CertificateTrustService.createClient('anx-cloud')
      ..connectionTimeout = const Duration(seconds: 15);
    var closed = false;
    void guard() {
      _check();
      if (cancelToken?.isCancelled == true) {
        throw const CloudServiceException('cancelled');
      }
    }

    void onChange() {
      try {
        guard();
      } on CloudServiceException {
        io.close(force: true);
      }
    }

    void close() {
      if (closed) return;
      closed = true;
      CloudServiceProfile.changes.removeListener(onChange);
      io.close(force: true);
    }

    CloudServiceProfile.changes.addListener(onChange);
    cancelToken?.whenCancel.then((_) => close());
    try {
      guard();
      final uri = Uri.parse('$base$path');
      final request = await io.openUrl(
          method,
          query == null || query.isEmpty
              ? uri
              : uri.replace(queryParameters: query));
      guard();
      request.followRedirects = false;
      request.headers
        ..set('Authorization', 'Bearer ${auth["token"]}')
        ..set('X-Anx-Library', auth['libraryId'])
        ..set('X-Anx-Generation', auth['generation']);
      if (revision != null) {
        request.headers.set('x-anx-services-version', revision);
      }
      allowed.forEach(request.headers.set);
      if (data != null) {
        request.headers.contentType = ContentType.json;
        await request.addStream(data);
        guard();
      }
      final response = await request.close().timeout(_group == 'mineru'
          ? const Duration(minutes: 5)
          : const Duration(minutes: 2));
      guard();
      final status = response.statusCode;
      if (status == 409 && _group.isNotEmpty) {
        throw _changed;
      }
      if (status == 401 ||
          status == 403 ||
          status >= 300 && (_group != 'ai' || status < 400)) {
        throw CloudServiceException('request_failed', status);
      }
      late StreamController<List<int>> output;
      StreamSubscription<List<int>>? input;
      void fail() {
        if (output.isClosed) return;
        try {
          guard();
          output.addError(_unavailable);
        } on CloudServiceException catch (error) {
          output.addError(error);
        }
        close();
        output.close();
      }

      output = StreamController<List<int>>(
        onListen: () {
          input = response.listen(
              (bytes) {
                try {
                  guard();
                  output.add(bytes);
                } on CloudServiceException {
                  fail();
                }
              },
              onError: (Object _) => fail(),
              cancelOnError: true,
              onDone: () {
                if (output.isClosed) return;
                try {
                  guard();
                } on CloudServiceException catch (error) {
                  output.addError(error);
                }
                close();
                output.close();
              });
        },
        onPause: () => input?.pause(),
        onResume: () => input?.resume(),
        onCancel: () {
          close();
          return input?.cancel();
        },
      );
      return http.StreamedResponse(output.stream, status, headers: {
        if (response.headers.contentType case final type?)
          'content-type': type.toString(),
      });
    } catch (error) {
      close();
      if (error is CloudServiceException) rethrow;
      guard();
      throw _unavailable;
    }
  }
}

const _protocols = {'anthropic', 'gemini', 'responses', 'openai'};
const _scenes = ['chat', 'inline', 'translate', 'ocr', 'title'];
const _optionalTasks = [
  'bookAgent',
  'webAgent',
  'followUp',
  'memory',
  'compression'
];

String _address(Object? raw) {
  if (raw is! String) return '';
  final uri = Uri.tryParse(raw.trim());
  if (uri == null ||
      !{'https', 'http'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return '';
  }
  return uri.toString().split(RegExp('[?#]')).first;
}

CloudServiceConfig _publicGroups(CloudServiceConfig raw, int revision) {
  final groups = <String, dynamic>{};
  final ai = raw['ai'];
  if (ai is Map && ai['providers'] is List) {
    final providers = <CloudServiceConfig>[];
    for (final p in (ai['providers'] as List).whereType<Map>()) {
      if (p['available'] == false) continue;
      final id = p['id'];
      final model = p['model'];
      final url = _address(p['baseUrl']);
      if (id is! String ||
          {'', '.', '..'}.contains(id) ||
          url.isEmpty ||
          model is! String ||
          model.isEmpty ||
          !_protocols.contains(p['protocol'] ?? 'openai')) {
        continue;
      }
      final models = {
        model,
        if (p['models'] case List list) ...list.whereType<String>()
      };
      final protocols = p['modelProtocols'];
      final limits = p['modelContextLimits'];
      providers.add({
        'id': id,
        'name': p['name'] is String ? p['name'] : id,
        'baseUrl': url,
        'enabled': (p['enabled'] ?? true) == true,
        'hasApiKey': p['hasApiKey'] == true,
        'model': model,
        'models': models.toList(),
        'protocol': p['protocol'] ?? 'openai',
        if (p['contextLimit'] is int) 'contextLimit': p['contextLimit'],
        if (p['temperature'] case num t when t.isFinite && t >= 0 && t <= 2)
          'temperature': t.toDouble(),
        if (p['maxTokens'] case int n
            when n > 0 && (n != 2048 || p['maxTokensExplicit'] == true))
          'maxTokens': n,
        'modelProtocols': {
          for (final m in models)
            if (protocols is Map && _protocols.contains(protocols[m]))
              m: protocols[m]
        },
        'modelContextLimits': {
          for (final m in models)
            if (limits is Map && limits[m] is int) m: limits[m]
        },
      });
    }
    if (providers.any((p) => p['enabled'] == true)) {
      final routes = ai['routes'];
      final efforts = ai['efforts'];
      final scenes = ai['scenes'];
      groups['ai'] = {
        'revision': revision,
        'providers': providers,
        if (ai['taskDefaults'] case Map choices when choices.isNotEmpty)
          'taskDefaults': {
            for (final name in _optionalTasks)
              if (choices.containsKey(name))
                name: switch (choices[name]) {
                  {'id': String id, 'model': String model} => {
                      'id': id,
                      'model': model,
                      if (const {'low', 'medium', 'high'}
                          .contains(choices[name]['effort']))
                        'effort': choices[name]['effort'],
                    },
                  _ => null,
                },
          },
        'activeProviderId':
            ai['activeProviderId'] is String ? ai['activeProviderId'] : '',
        if (scenes is Map)
          'scenes': {
            for (final scene in _scenes)
              if (scenes.containsKey(scene))
                scene: switch (scenes[scene]) {
                  {'id': String id, 'model': String model} => {
                      'id': id,
                      'model': model
                    },
                  _ => null,
                }
          },
        'routes': {
          for (final scene in _scenes)
            if (routes is Map)
              if (routes[scene] case {'id': String id, 'model': String model})
                scene: {'id': id, 'model': model}
        },
        'efforts': {
          for (final scene in _scenes)
            if (efforts is Map &&
                {'auto', 'low', 'medium', 'high', ''}.contains(efforts[scene]))
              scene: efforts[scene]
        },
      };
    }
  }
  for (final group in [
    'translate',
    'selectionTranslate',
    'tts',
    'search',
    'mineru'
  ]) {
    final config = raw[group];
    if (config is! Map) continue;
    final translation = group == 'translate' || group == 'selectionTranslate';
    final endpoint = translation
        ? config['effectiveBaseUrl'] ?? config['baseUrl']
        : config['baseUrl'];
    final address = _address(endpoint);
    if (address.isEmpty && !translation ||
        group == 'mineru' &&
            !MineruClient.validConfig(
                url: address,
                token: '',
                requireToken: config['hasApiKey'] != true) ||
        group == 'tts' && (config['engine'] ?? 'browser') == 'browser') {
      continue;
    }
    groups[group] = {
      'revision': revision,
      'baseUrl': address,
      if (endpoint is String && Uri.parse(endpoint).hasQuery)
        'destinationHash': sha256.convert(utf8.encode(endpoint)).toString(),
      'hasApiKey': config['hasApiKey'] == true,
      if (translation) ...{
        'available': address.isNotEmpty &&
            (config['provider'] == 'ai' ||
                config['hasApiKey'] == true ||
                (config['baseUrl'] ?? '') != '' ||
                !config.containsKey('hasApiKey')),
        for (final field in [
          'provider',
          'effectiveProviderId',
          'effectiveModel',
          'effectiveProtocol',
          'sourceLang',
          'targetLang',
          'region',
          'defaultMode'
        ])
          if (config[field] is String) field: config[field],
        if (config['stackedMobile'] is bool)
          'stackedMobile': config['stackedMobile'],
      },
      if (group == 'tts') ...{
        for (final field in ['engine', 'model', 'voice'])
          if (config[field] is String) field: config[field],
        if (config['speed'] is num) 'speed': config['speed'],
        // A legacy profile has no hash even if the cached voice once had
        // instructions. Hash the empty value too, so clearing them is safe.
        if (const {'openai', 'custom'}.contains(config['engine']))
          'instructionsHash': sha256
              .convert(utf8.encode(config['instructions']?.toString().trim() ?? ''))
              .toString(),
      },
    };
  }
  // Only the enclosing service holds the global revision. Comparing a nested
  // revision would revoke translation consent on every unrelated service edit.
  final selection = groups.remove('selectionTranslate') as CloudServiceConfig?;
  selection?.remove('revision');
  final full = groups['translate'];
  if (full?['available'] != true && selection?['available'] != true) {
    groups.remove('translate');
  } else if (selection != null) {
    groups['translate'] = {
      'revision': revision,
      'available': false,
      ...?full as CloudServiceConfig?,
      'selection': selection,
    };
  }
  return groups;
}
