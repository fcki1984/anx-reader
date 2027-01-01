import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import 'api_helpers.dart';

String memoryRevision(ThoughtVersions versions) =>
    sha256.convert(utf8.encode(jsonEncode(versions.toJson()))).toString();

/// Save content, pause state and undo history in one transaction. Old clients
/// can still write content alone. Even deleted records require the exact stamp.
Future<Response> changeMemories(
    Request request, CloudDatabase db, CloudEventBus events) async {
  final principal = requirePrincipal(request);
  final revisions = <String, String>{};
  final locals = <String, Map?>{};
  int? webRevision;
  try {
    final body = await readJsonBody(request);
    final writes = body['writes'] as List;
    if (writes.isEmpty) throw const FormatException();
    final seq = await db.writeTxn(() {
      final changes = <String, dynamic>{};
      final originals = <String, List<Map>>{};
      final restored = <String>{};
      for (final raw in writes) {
        final previous = (raw as Map)['previousLocal'];
        if (previous is! Map || previous['originals'] is! List) continue;
        for (final original in previous['originals']) {
          if (original is Map && original['id'] is String) {
            (originals[original['id']] ??= []).add(original);
          }
        }
      }
      for (final raw in writes) {
        final row = raw as Map;
        final id = row['id'] as String;
        if (changes.containsKey(id) ||
            !RegExp(r'^[0-9]{1,19}$').hasMatch(id) ||
            !row.containsKey('data')) throw const FormatException();
        if (row.containsKey('local') || row.containsKey('previousLocal')) {
          if (!principal.viaCookie ||
              request.headers['x-anx-device'] != principal.deviceId ||
              row['previousLocal'] is! Map ||
              !row.containsKey('local') ||
              row['local'] is! Map?) throw const FormatException();
          final flags = db.db.select(
              'SELECT state_value FROM web_state WHERE state_key=?',
              ['personal-memory-v1.$id']).firstOrNull?['state_value'];
          final previous =
              flags == null ? const {} : jsonDecode(flags as String);
          if (!const DeepCollectionEquality()
              .equals(previous, row['previousLocal'])) {
            throw const _MemoryChanged();
          }
          locals[id] = row['local'] as Map?;
        }
        final existing = db.db.select(
            "SELECT payload_json FROM reading_data_items WHERE kind='memories' AND item_key=?",
            [id]).firstOrNull;
        final current = existing == null
            ? null
            : ThoughtVersions.fromJson(
                jsonDecode(existing['payload_json'] as String));
        if (current == null
            ? row['revision'] != null || row['data'] == null
            : current.pending ||
                memoryRevision(current) != row['revision'] ||
                (current.deleted && row['data'] == null)) {
          throw const _MemoryChanged();
        }
        final restoring = row['restore'] == true;
        var automatic = false;
        if (restoring) {
          const equal = DeepCollectionEquality();
          final local = locals[id];
          final original = originals[id]
              ?.where((o) =>
                  equal.equals(o['data'], row['data']) &&
                  equal.equals(o['local'], local))
              .firstOrNull;
          if (original == null ||
              local == null ||
              row['data'] == null ||
              original['revision'] != null &&
                  original['revision'] != row['revision']) {
            throw const _MemoryChanged();
          }
          final previous = row['previousLocal'] as Map;
          if ((previous['corrected'] == true || previous['edited'] == true) &&
              previous['paused'] == true &&
              (previous['originals'] as List?)?.length == 1) {
            local['paused'] = true;
          }
          automatic = original['revision'] != null &&
              local['automatic'] == true &&
              local['manual'] != true;
          if (automatic) restored.add(id);
        }
        Map<String, dynamic>? payload;
        if (row['data'] != null) {
          if (row['data'] is! Map) throw const FormatException();
          payload = Map<String, dynamic>.from(row['data'] as Map);
          // Older clients may edit an automatically sourced memory without
          // knowing this field. Keep its cloud provenance unless the record is
          // being deleted or restored from an explicit undo receipt.
          if (!restoring &&
              !payload.containsKey('sources') &&
              current?.visible != null) {
            final previous = jsonDecode(current!.visible!);
            if (previous is Map && previous['sources'] is List) {
              payload['sources'] = previous['sources'];
            }
          }
        }
        final encoded = payload == null
            ? null
            : ReadingRecord.fromWeb('memories', id, jsonEncode(payload));
        final stamp = db.nextServerHlc(
            nodeId: automatic
                ? 'automatic-memory-${db.libraryId}'
                : principal.deviceId,
            observe: current?.primary);
        final next = current == null
            ? ThoughtVersions.initial(stamp, encoded)
            : current.write(stamp, encoded);
        revisions[id] = memoryRevision(next);
        changes[id] = next.toJson();
      }
      final accepted = db.putReadingDataRecordsInTxn(
          kind: 'memories',
          incomingRecords: changes,
          sourceDevice: principal.deviceId);
      if (locals.isNotEmpty) {
        final next = webRevision = db.webRevision + 1;
        db.setMeta('web_revision', '$next');
        for (final MapEntry(key: id, value: local) in locals.entries) {
          final key = 'personal-memory-v1.$id';
          if (local == null) {
            db.db.execute('DELETE FROM web_state WHERE state_key=?', [key]);
            db.setMeta('web_last_delete', '$next');
            continue;
          }
          // An undo is a new reader decision. A job that started before
          // this restore must not immediately overwrite the restored text.
          if (restored.contains(id)) local['sourceRevision'] = accepted;
          // Rebind only the top level. Older steps in the history retain
          // their own versions until this step is explicitly restored.
          for (final original in local['originals'] as List? ?? const []) {
            if (original is! Map || original['id'] is! String) {
              throw const FormatException();
            }
            final updated = revisions[original['id']];
            if (updated != null) original['revision'] = updated;
          }
          db.db.execute(
              'INSERT OR REPLACE INTO web_state '
              '(state_key,state_value,revision,session_id) VALUES (?,?,?,NULL)',
              [key, jsonEncode(local), next]);
        }
      }
      return accepted;
    });
    if (webRevision != null) events.publishWebState(webRevision!, null);
    events.publish(CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          for (final id in revisions.keys)
            {'type': 'reading_data.updated', 'kind': 'memories', 'itemKey': id}
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch));
    return jsonOk({
      'seq': seq,
      'revisions': revisions,
      if (locals.isNotEmpty) 'locals': locals
    });
  } on _MemoryChanged {
    return jsonError(409, 'memory_changed', '原记忆已变化，请刷新后核对。');
  } on TypeError {
    return jsonError(400, 'bad_memory', '请检查记忆内容和版本。');
  } on FormatException {
    return jsonError(400, 'bad_memory', '请检查记忆内容和版本。');
  }
}

class _MemoryChanged implements Exception {
  const _MemoryChanged();
}
