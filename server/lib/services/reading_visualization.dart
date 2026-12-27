import 'dart:convert';

import 'package:anx_sync_core/chat_transcript.dart';
import 'package:anx_sync_core/visualization_document.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:uuid/uuid.dart';

import '../db/cloud_database.dart';
import '../routes/api_helpers.dart';
import 'model_transport.dart';

const _name = 'render_visualization';

/// The model sees only the receipt. The accepted source belongs to this turn.
ReaderTool visualizationTool(void Function(Json) accept) =>
    ReaderTool.structured(
        VisualizationInput.description, VisualizationInput.schema,
        (input) async {
      if (VisualizationInput.textFromInput(input) == null) {
        throw const FormatException('Provide a standalone text answer.');
      }
      VisualizationInput.validateMarkup(input);
      accept(input);
      return const {'accepted': true};
    });

/// Only the native reasoning envelope can contain a historical tool receipt.
/// Never interpret tool-like markup in the visible answer as authorization.
Json? _historical(Map message) {
  final raw = message['reasoningContent'];
  final content = message['content'];
  final reasoning = raw is String && raw.isNotEmpty
      ? raw
      : content is String && content.contains('<think>')
          ? splitReasoningEnvelope(content).reasoningContent
          : '';
  if (!reasoning.contains(_name)) return null;
  for (final step in parseReasoningContent(reasoning).toolSteps.reversed) {
    if (step.name != _name || step.status != 'success') continue;
    try {
      if (jsonDecode(step.output ?? '')
          case {'name': _name, 'status': 'ok', 'data': {'accepted': true}}) {
        final input = jsonDecode(step.input ?? '');
        if (input is Json) return input;
      }
    } on FormatException {
      // Keep reading older receipts if the newest one was damaged.
    }
  }
  return null;
}

Json? _view(Json data, int position) {
  final messages = data['messages'];
  if (messages is! List || position < 0 || position >= messages.length)
    return null;
  final message = messages[position];
  if (message is! Map || message['type'] != 'ai') return null;
  final extra = data['_webMeta'];
  final meta =
      extra is List && position < extra.length ? extra[position] : null;
  if (meta is Map && meta.containsKey('visualization')) {
    final stored = meta['visualization'];
    return stored is Json ? stored : null;
  }
  return _historical(message);
}

/// The session list carries plain strings only. Source never comes from
/// browser input and is only rendered on an explicitly opened revision.
Json? visualizationSummary(Json data, int position) {
  final input = _view(data, position);
  if (input == null) return null;
  final text = VisualizationInput.textFromInput(input);
  try {
    VisualizationInput.validate(input);
    final fallback =
        text ?? VisualizationInput.legacyText(input['html'] as String);
    return {
      'title': input['title'],
      'text': fallback.length > 4096 ? fallback.substring(0, 4096) : fallback,
      'available': true,
      if (input['sources'] != null) 'sources': input['sources'],
    };
  } on FormatException {
    return text == null
        ? null
        : {'title': '交互视图', 'text': text, 'available': false};
  }
}

class ReadingVisualizationRoutes {
  ReadingVisualizationRoutes(this.db);
  final CloudDatabase db;

  Router get router => Router()..get('/api/ai/visualization', _open);

  Response _open(Request request) {
    if (request.headers['x-anx-visualization'] != 'open') {
      return jsonError(403, 'open_required', '请在原回复中打开交互视图。');
    }
    final params = request.url.queryParameters;
    final id = params['sessionId'] ?? '';
    final rev = int.tryParse(params['revision'] ?? '');
    final pos = int.tryParse(params['position'] ?? '');
    if (id.isEmpty || rev == null || rev <= 0 || pos == null || pos < 0) {
      return jsonError(400, 'invalid_view', '请在原回复中重新打开视图。');
    }
    final rows = db.db.select(
        'SELECT payload_json FROM ai_sessions WHERE session_id=? AND server_seq=? AND is_deleted=0',
        [id, rev]);
    if (rows.isEmpty)
      return jsonError(409, 'conversation_changed', '会话已更新，请刷新后再试。');
    try {
      final data = jsonDecode(rows.single['payload_json'] as String);
      if (data is! Json || data['id'] != id) throw const FormatException();
      final input = _view(data, pos);
      if (input == null) throw const FormatException();
      VisualizationInput.validate(input);
      final channel = const Uuid().v4();
      return jsonOk({
        'channel': channel,
        'document': visualizationDocument(
          html: input['html'] as String,
          dark: params['theme'] == 'dark',
          language: params['language'] ?? 'zh-CN',
          webChannel: channel,
        )
      }, headers: {
        'content-security-policy':
            "default-src 'none'; frame-ancestors 'none'; sandbox"
      });
    } on FormatException {
      return jsonError(422, 'unavailable_view', '交互视图不可用，请查看文字回复。');
    }
  }
}
