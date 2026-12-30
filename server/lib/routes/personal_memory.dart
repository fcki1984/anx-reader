import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import 'api_helpers.dart';

String memoryRevision(ThoughtVersions versions) =>
    sha256.convert(utf8.encode(jsonEncode(versions.toJson()))).toString();

/// Apply a merge or its inverse as one change. The browser keeps the originals
/// locally. A write must match even a deleted record's exact revision.
Future<Response> changeMemories(
    Request request, CloudDatabase db, CloudEventBus events) async {
  final principal = requirePrincipal(request);
  final revisions = <String, String>{};
  try {
    final body = await readJsonBody(request, maxBytes: 1024 * 1024);
    final writes = body['writes'] as List;
    if (writes.isEmpty || writes.length > 501) throw const FormatException();
    final seq = await db.writeTxn(() {
      final changes = <String, dynamic>{};
      for (final raw in writes) {
        final row = raw as Map;
        final id = row['id'] as String;
        if (changes.containsKey(id) ||
            !RegExp(r'^[0-9]{1,19}$').hasMatch(id) ||
            !row.containsKey('data')) throw const FormatException();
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
        Map<String, dynamic>? payload;
        if (row['data'] != null) {
          if (row['data'] is! Map) throw const FormatException();
          payload = Map<String, dynamic>.from(row['data'] as Map);
          // Older clients may edit an automatically sourced memory without
          // knowing this field. Keep its cloud provenance unless the record is
          // being deleted or restored from an explicit undo receipt.
          if (!payload.containsKey('sources') && current?.visible != null) {
            final previous = jsonDecode(current!.visible!);
            if (previous is Map && previous['sources'] is List) {
              payload['sources'] = previous['sources'];
            }
          }
          final sources = payload['sources'];
          if (sources != null &&
              (sources is! List ||
                  sources.length > 20 ||
                  sources.any((source) =>
                      source is! Map ||
                      source['sessionId'] is! String ||
                      (source['sessionId'] as String).isEmpty ||
                      (source['sessionId'] as String).length > 200 ||
                      source['messageId'] is! String ||
                      (source['messageId'] as String).isEmpty ||
                      (source['messageId'] as String).length > 200))) {
            throw const FormatException();
          }
        }
        final encoded = payload == null
            ? null
            : ReadingRecord.fromWeb('memories', id, jsonEncode(payload));
        final stamp = db.nextServerHlc(
            nodeId: principal.deviceId, observe: current?.primary);
        final next = current == null
            ? ThoughtVersions.initial(stamp, encoded)
            : current.write(stamp, encoded);
        revisions[id] = memoryRevision(next);
        changes[id] = next.toJson();
      }
      return db.putReadingDataRecordsInTxn(
          kind: 'memories',
          incomingRecords: changes,
          sourceDevice: principal.deviceId);
    });
    events.publish(CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          for (final id in revisions.keys)
            {'type': 'reading_data.updated', 'kind': 'memories', 'itemKey': id}
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch));
    return jsonOk({'seq': seq, 'revisions': revisions});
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
