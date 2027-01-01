import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import '../services/ai_failure.dart';
import '../services/cloud_services_config.dart';
import '../services/conversation_codec.dart';
import '../services/model_transport.dart';
import '../services/turn_assistance.dart';
import 'api_helpers.dart';

/// Explicit reader actions only. No chat tool, implicit model or bulk DELETE.
class ChatMaintenanceRoutes {
  ChatMaintenanceRoutes(this.db, this.events, this.config,
      {required this.isReplying});
  final bool Function(String id) isReplying;
  final CloudDatabase db;
  final CloudEventBus events;
  final CloudServicesConfigStore config;

  Router get router => Router()
    ..post('/api/ai/maintenance/clear', _clear)
    ..post('/api/ai/maintenance/title', _title);

  Document _stored(Request req, String id, int revision,
      {bool ordinary = false}) {
    if (isReplying(id) ||
        req.headers['x-anx-library'] != db.libraryId ||
        req.headers['x-anx-generation'] != db.generation) {
      throw const ConversationConflict();
    }
    final row = db.db.select('''
      SELECT payload_json, pinned, archived FROM ai_sessions
      WHERE session_id=? AND server_seq=? AND is_deleted=0
    ''', [id, revision]).firstOrNull;
    if (row == null) throw const ConversationConflict();
    final data = ConversationCodec.native(jsonDecode(row['payload_json']));
    if (data['id'] != id ||
        ordinary &&
            (row['pinned'] != 0 ||
                row['archived'] != 0 ||
                data['pinned'] == true ||
                data['archived'] == true)) {
      throw const ConversationConflict();
    }
    return data;
  }

  Future<Response> _clear(Request req) async {
    final principal = requirePrincipal(req);
    final targets = <String, int>{};
    try {
      final body = await readJsonBody(req, maxBytes: 2 << 20);
      final rows = body['targets'];
      if (rows is! List || rows.isEmpty || body['confirmed'] != true) {
        throw const FormatException();
      }
      for (final row in rows) {
        if (row is! Map ||
            row['id'] is! String ||
            row['revision'] is! int ||
            targets.containsKey(row['id']) ||
            (row['id'] as String).trim().isEmpty) {
          throw const FormatException();
        }
        targets[row['id']] = row['revision'];
      }
    } on FormatException {
      return jsonError(400, 'invalid_clear', '请核对要清理的对话后再确认。');
    }
    final seq = await db.writeTxn(() {
      final cleared = <String, List<String>>{};
      for (final item in targets.entries) {
        final data = _stored(req, item.key, item.value, ordinary: true);
        final web = ConversationCodec.web(data, item.value);
        if (web['readOnly'] == true ||
            (web['messages'] as List).lastOrNull?['role'] == 'user') {
          throw const ConversationConflict();
        }
        cleared[item.key] = [ConversationCodec.cleanupVersion(data)];
      }
      // Match the native clear operation. A later offline edit must survive,
      // whereas a single-chat deletion writes a permanent tombstone.
      return db.putAiHistoryBundleInTxn(
        bundle: {'baseRevision': db.historyRevision, 'ordinaryClears': cleared},
        sourceDevice: principal.deviceId,
      );
    });
    _notify(req, seq, [
      for (final id in targets.keys) {'type': 'ai.deleted', 'sessionId': id},
    ]);
    return jsonOk({'count': targets.length});
  }

  Future<Response> _title(Request req) async {
    final principal = requirePrincipal(req);
    final Document body;
    try {
      body = await readJsonBody(req, maxBytes: 16384);
    } on FormatException {
      return jsonError(400, 'invalid_title', '请重新选择对话。');
    }
    final id = body['id'], revision = body['revision'];
    final reset = body['action'] == 'reset';
    if (id is! String ||
        revision is! int ||
        (!reset &&
            (body['action'] != 'generate' || body['confirmed'] != true))) {
      return jsonError(400, 'invalid_title', '请确认标题操作。');
    }
    final data = _stored(req, id, revision);
    final web = ConversationCodec.web(data, revision);
    if (web['readOnly'] == true) throw const ConversationConflict();
    Document? provider;
    if (reset) {
      if (data['customTitle'] == null) throw const ConversationConflict();
      final now = DateTime.now();
      data['customTitle'] = null;
      data['updatedAt'] = now.millisecondsSinceEpoch;
      data['fieldUpdates'] = {
        ...?data['fieldUpdates'] as Map?,
        'customTitle': now.microsecondsSinceEpoch,
      };
    } else {
      final tip = body['tip'];
      final leaves =
          web['leaves'] as List? ?? [(web['messages'] as List).length - 1];
      if (tip is! int ||
          tip < 0 ||
          !leaves.contains(tip) ||
          data['customTitle'] != null && data['customTags'] != null) {
        throw const ConversationConflict();
      }
      final first = ConversationCodec.branch(web, tip: tip).take(2).toList();
      // The extracted pair no longer includes internal tool steps.
      for (final message in first) {
        message.remove('parent');
      }
      final turn = first.length != 2
          ? null
          : TurnAssistance.fromSession({'messages': first}, first.last['id'],
              title: true);
      if (turn == null) {
        return jsonError(400, 'missing_turn', '当前分支没有完整的首轮问答。');
      }
      final pair = body['fullTurn'] == true ? turn : turn.legacy(true);
      provider = config.forScene('title');
      final expected = body['destination'];
      if (provider == null ||
          (provider['baseUrl'] ?? '').toString().isEmpty ||
          expected is! Map ||
          expected['revision'] != config.revision ||
          ['id', 'model', 'baseUrl', 'protocol']
              .any((k) => expected[k] != provider![k])) {
        return jsonError(409, 'model_changed', '标题模型或服务地址已变更，请刷新后核对。');
      }
      final client = http.Client();
      try {
        final reply = StringBuffer();
        // An RPM queue can outlive a deletion, a rename or a library restore.
        // Recheck the confirmed revision before sending any text.
        final key = await config.acquire(provider, affinity: id, allowed: () {
          _stored(req, id, revision);
          return true;
        });
        config.checkProvider(provider);
        _stored(req, id, revision);
        await streamModel(client,
            provider: {...provider, 'apiKey': key},
            timeout: const Duration(seconds: 30),
            systemPrompt: TurnAssistance.titlePrompt,
            excerpt: pair.excerpt,
            messages: [
              {'role': 'user', 'content': pair.input}
            ],
            onDelta: reply.write);
        final generated = <String, dynamic>{'customTags': data['customTags']};
        TurnAssistance.applyTitle(generated, reply.toString());
        final fields = <String>[
          if (data['customTitle'] == null) 'generatedTitle',
          if (generated['generatedTags'] != null) 'generatedTags',
        ];
        if (fields.isEmpty) throw const FormatException();
        data['updatedAt'] = generated['updatedAt'];
        data['fieldUpdates'] = {
          ...?data['fieldUpdates'] as Map?,
          for (final field in fields) field: generated['fieldUpdates'][field],
        };
        for (final field in fields) {
          data[field] = generated[field];
        }
      } on ConversationConflict {
        rethrow;
      } on ServicesChanged {
        return jsonError(409, 'model_changed', '标题模型已变更，请刷新后核对。');
      } catch (error) {
        final reason = TurnAssistance.failureCode(error);
        final problem = reason == 'model_context_limit'
            ? '标题模型的上下文窗口不足。'
            : AiFailure.description(reason, model: '标题模型') ?? '生成失败。';
        return jsonError(502, 'title_failed', '${problem}原有标题和标签已保留。');
      } finally {
        client.close();
      }
    }
    final seq = await db.writeTxn(() {
      _stored(req, id, revision);
      if (!reset &&
          jsonEncode(config.forScene('title')) != jsonEncode(provider)) {
        throw const ConversationConflict();
      }
      final seq = db.nextServerSeqForEntity(
          entityType: 'ai_history',
          entityKey: id,
          sourceDevice: principal.deviceId);
      db.db.execute('''
        UPDATE ai_sessions SET title=?, payload_json=?, hlc=?, server_seq=? WHERE session_id=?
      ''', [
        data['customTitle'] ?? data['generatedTitle'] ?? data['title'] ?? '新对话',
        jsonEncode(data),
        db.nextServerHlc(nodeId: principal.deviceId).encode(),
        seq,
        id
      ]);
      return seq;
    });
    _notify(req, seq, [
      {'type': 'ai.updated', 'sessionId': id}
    ]);
    return jsonOk({'seq': seq});
  }

  void _notify(Request req, int seq, List<Document> changes) {
    final principal = requirePrincipal(req);
    events.publish(CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: changes,
        timestampMs: DateTime.now().millisecondsSinceEpoch));
  }
}
