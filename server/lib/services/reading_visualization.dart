import 'dart:convert';

import 'package:anx_sync_core/chat_transcript.dart';
import 'package:anx_sync_core/visualization_document.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:uuid/uuid.dart';

import '../db/cloud_database.dart';
import '../routes/api_helpers.dart';
import 'model_transport.dart';
import 'search_permissions.dart';

const _name = 'render_visualization';

// Keep the declaration concise. Put rendering tips beside the HTML argument.
const _webGuide = 'Create an interactive offline view when it helps the reader '
    'explore facts, vary inputs or practise. Combine related charts, relationship '
    'maps and flashcards, or make separate calls for distinct views. Each call '
    'adds a new result and preserves earlier ones. Give a standalone alternative '
    'in text and the main answer in your reply. Use only evidence numbers from '
    'this turn in sources. A button can offer a draft for reader confirmation '
    'with openwebui.sendMessage(text). It cannot send a message.';
const _htmlGuide =
    'Use plain HTML and a classic inline script at the end. Use textContent, '
    'value, style, classList or canvas 2D. Avoid innerHTML, onclick, forms, '
    'external libraries, links and network requests. '
    'Use a fluid single column, wrapping labels and touch buttons. '
    'For charts, label CSS bars or SVG with viewBox, show values and units, '
    'and update a visible result on input. In maps, label links and let node '
    'buttons reveal connections and evidence. For flashcards, show one question, '
    'reveal its answer on demand, then advance and hide the next answer. '
    'Bind each control directly, e.g. '
    'document.getElementById("flip").addEventListener("click",()=>{'
    'const a=document.getElementById("answer");a.hidden=!a.hidden}); '
    'Do not rely on page access, storage or saving progress.';
final _fields = VisualizationInput.schema['properties'] as Json;
final _webSchema = {
  ...VisualizationInput.schema,
  'properties': {
    ..._fields,
    'title': {'type': 'string', 'description': 'Title of this view'},
    'text': {
      'type': 'string',
      'description': 'Standalone plain text answer. No markup.'
    },
    'sources': {
      ..._fields['sources'],
      'items': {'type': 'integer', 'minimum': 1},
    },
    'html': {
      ..._fields['html'],
      'description': 'Complete local view. $_htmlGuide',
    },
  },
};

// Recheck every non-HTML field before keeping a text-only alternative.
Json _textOnly(Json input) {
  VisualizationInput.validate({...input, 'html': '<p></p>'}, web: true);
  return {...input}..remove('html');
}

/// Store each result in call order, including usable plain alternatives.
/// Keep the first view in its original shape for older readers. Only the
/// receipt is returned to the model, never a copy of the HTML.
ReaderTool visualizationTool(void Function(Json) accept) {
  final views = <Json>[];
  return ReaderTool.structured(_webGuide, _webSchema, (input) async {
    if (VisualizationInput.textFromInput(input, web: true) == null) {
      throw const ToolInputError(
          'Supply a standalone plain text answer in text.');
    }
    Json view;
    try {
      VisualizationInput.validateMarkup(input, web: true);
      view = input;
    } on FormatException {
      view = _textOnly(input);
    }
    final index = views.length;
    accept(views.isEmpty
        ? view
        : {
            ...views.first,
            'additionalViews': [...views.skip(1), view],
          });
    views.add(view);
    final rendered = view.containsKey('html');
    return {
      'accepted': rendered,
      'viewIndex': index,
      if (!rendered)
        'fallback':
            'Only the plain text alternative was saved. You can correct the local HTML and call again. Use an inline script with addEventListener, no external scripts, modules or inline event attributes.',
    };
  });
}

/// Only the native reasoning envelope can contain a historical tool receipt.
/// Never interpret tool-like markup in the visible answer as authorization.
List<Json?> _historical(Map message) {
  final raw = message['reasoningContent'];
  final content = message['content'];
  final reasoning = raw is String && raw.isNotEmpty
      ? raw
      : content is String && content.contains('<think>')
          ? splitReasoningEnvelope(content).reasoningContent
          : '';
  if (!reasoning.contains(_name)) return const [];
  final views = <Json?>[];
  for (final step in parseReasoningContent(reasoning).toolSteps) {
    if (step.name != _name || step.status == 'pending') continue;
    try {
      final input = jsonDecode(step.input ?? '');
      if (input is! Json) continue;
      if (step.status == 'success') {
        if (jsonDecode(step.output ?? '')
            case {'name': _name, 'status': 'ok', 'data': {'accepted': true}}) {
          // A legacy receipt authorizes only what that native reader could
          // open. Never promote a rejected or malformed source to a Web view.
          try {
            VisualizationInput.validate(input);
            views.add(input);
            continue;
          } on FormatException {
            // Recover only the separately supplied text below.
          }
        } else {
          continue;
        }
      } else if (step.status != 'failed') {
        continue;
      }
      final text = VisualizationInput.textFromInput(input, web: true);
      if (text != null) views.add({'title': '交互视图', 'text': text});
    } on FormatException {
      // A damaged receipt cannot grant access to executable markup.
    }
  }
  return views;
}

List<Json?> _views(Json data, int position) {
  final messages = data['messages'];
  if (messages is! List || position < 0 || position >= messages.length)
    return const [];
  final message = messages[position];
  if (message is! Map || message['type'] != 'ai') return const [];
  final extra = data['_webMeta'];
  final meta =
      extra is List && position < extra.length ? extra[position] : null;
  if (meta is Map && meta.containsKey('visualization')) {
    final stored = meta['visualization'];
    if (stored is! Json) return const [];
    final more = stored['additionalViews'];
    if (more is! List) return [stored];
    return [
      Json.of(stored)..remove('additionalViews'),
      for (final item in more) item is Json ? item : null,
    ];
  }
  return _historical(message);
}

/// The session list carries plain strings only. Keep the original indices
/// even if an old record is damaged, so an open request never selects a
/// different view. Source is only returned for an explicitly opened revision.
Json? visualizationSummary(Json data, int position) {
  final summaries = _views(data, position).map(_summary).toList();
  if (summaries.every((view) => view == null)) return null;
  const unavailable = {
    'title': '交互视图',
    'text': '此视图不可用，请查看文字回复。',
    'available': false
  };
  return {
    ...summaries.first ?? unavailable,
    if (summaries.length > 1)
      'additionalViews': [
        for (final view in summaries.skip(1)) view ?? unavailable,
      ],
  };
}

Json? _summary(Json? input) {
  if (input == null) return null;
  final text = VisualizationInput.textFromInput(input, web: true);
  try {
    VisualizationInput.validate(input, web: true);
    final fallback = text ??
        VisualizationInput.legacyText(input['html'] as String, web: true);
    return {
      'title': input['title'],
      'text': fallback,
      'available': true,
      if (input['sources'] != null) 'sources': input['sources'],
    };
  } on FormatException {
    if (text == null) return null;
    try {
      return {..._textOnly(input), 'text': text, 'available': false};
    } on FormatException {
      return {'title': '交互视图', 'text': text, 'available': false};
    }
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
    final index = int.tryParse(params['viewIndex'] ?? '0');
    if (id.isEmpty ||
        rev == null ||
        rev <= 0 ||
        pos == null ||
        pos < 0 ||
        index == null ||
        index < 0) {
      return jsonError(400, 'invalid_view', '请在原回复中重新打开视图。');
    }
    final rows = db.db.select(
        'SELECT payload_json FROM ai_sessions WHERE session_id=? AND server_seq=? AND is_deleted=0',
        [id, rev]);
    if (rows.isEmpty)
      return jsonError(409, 'conversation_changed', '会话已更新，请刷新后再试。');
    // The conversation revision does not change when a different browser
    // revokes a tool. Match the grants used by the reader at open time too.
    final access = SearchPermissions(db,
        session: id,
        webVisit: requirePrincipal(request).viaCookie,
        books: false,
        notes: false,
        webEndpoint: null,
        additionalTools: const [_name]);
    if (!access.current()) {
      return jsonError(
          403, 'permission_changed', '交互展示未启用，请查看文字回复或核对本对话的工具设置。');
    }
    try {
      final data = jsonDecode(rows.single['payload_json'] as String);
      if (data is! Json || data['id'] != id) throw const FormatException();
      final views = _views(data, pos);
      if (index >= views.length) throw const FormatException();
      final input = views[index];
      if (input == null) throw const FormatException();
      VisualizationInput.validateMarkup(input, web: true);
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
