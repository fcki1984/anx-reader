import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;

import '../session_tools.dart';
import '../visualization_document.dart';
import 'ai_tool_registry.dart';
import 'base_tool.dart';

/// The model can describe a view but cannot make the reader open it. Only a
/// successful tool event carries a document. The receipt is deliberately tiny.
class VisualizationTool extends RepositoryTool<JsonMap, JsonMap> {
  static const id = 'render_visualization';
  static const maxBytes = visualizationMaxBytes;
  static const _maxText = 4096;
  final String? sessionId;

  VisualizationTool(this.sessionId)
      : super(
          name: id,
          description:
              'Call this tool before explaining when the reader wants to vary inputs, '
              'explore a relationship or try an interactive example. Skip simple facts. '
              'Use established facts. Include a short standalone answer in text and in your final reply. '
              'Keep it small. Use plain offline HTML and one classic inline script at the end. '
              'For a calculator, a labeled input and live output suffice. '
              'Use getElementById/querySelector, addEventListener, textContent, '
              'value, checked, style, classList, setAttribute or canvas 2D. '
              'No innerHTML, onclick, onload, forms, links, libraries, CDN or network. '
              'A button may call openwebui.sendMessage(text) to suggest a draft '
              'for reader confirmation. Never claim it was sent.',
          inputJsonSchema: const {
            'type': 'object',
            'properties': {
              'title': {
                'type': 'string',
                'description': 'Short title, up to 160 characters'
              },
              'text': {
                'type': 'string',
                'description':
                    'Plain text alternative with the main result, up to 4096 characters. No markup.',
              },
              'html': {
                'type': 'string',
                'description': 'Complete local view, up to 256 KiB'
              },
              'sources': {
                'type': 'array',
                'items': {'type': 'integer'},
                'description':
                    'Optional evidence numbers from this turn used in the view'
              },
            },
            'required': ['title', 'text', 'html'],
            'additionalProperties': false,
          },
        );

  @override
  JsonMap parseInput(JsonMap json) {
    // Providers may ignore required schema fields. For live calls require a
    // readable result up front, even if the HTML turns out to be too large.
    if (textFromInput(json) == null) {
      throw const FormatException(
          'Provide the main result in text (up to 4096 characters) or reply in plain text without the tool.');
    }
    return json;
  }

  static String? textFromInput(JsonMap input) {
    final value = input['text'];
    if (value is! String || value.length > _maxText || value.trim().isEmpty) {
      return null;
    }
    return value.trim();
  }

  /// Older chats sometimes contain static labels and no accompanying reply.
  /// Read those on demand, without executing the document or exposing scripts.
  static String legacyText(String source) {
    if (!visualizationFits(source)) return '';
    final body = html.parse(source).body;
    if (body == null) return '';
    final labels = <String>[];
    final pending = [for (final node in body.nodes.reversed) node];
    while (pending.isNotEmpty) {
      final node = pending.removeLast();
      if (node is dom.Text) {
        final label = node.data.trim();
        if (label.isNotEmpty) labels.add(label);
      } else if (node is dom.Element &&
          !const {'style', 'script', 'template', 'iframe', 'object'}
              .contains(node.localName) &&
          !node.attributes.containsKey('hidden')) {
        pending.addAll(node.nodes.reversed);
      }
    }
    return labels.join('\n');
  }

  /// Never save rejected HTML. The separate text can be read even when the
  /// model stops immediately after the failed call.
  static String? fallbackInput(JsonMap input) {
    final source = input['html'];
    final fallback = {
      if (textFromInput(input) case final text?) 'text': text,
      if (source is String && !visualizationFits(source)) 'oversize': true,
    };
    return fallback.isEmpty ? null : jsonEncode(fallback);
  }

  static void validate(JsonMap input) {
    final title = input['title'];
    final html = input['html'];
    final sources = input['sources'];
    // Older saved calls did not carry a text alternative.
    if (input.keys.any((key) =>
            !const {'title', 'text', 'html', 'sources'}.contains(key)) ||
        (input.containsKey('text') && textFromInput(input) == null) ||
        title is! String ||
        title.trim().isEmpty ||
        title.length > 160 ||
        html is! String ||
        !visualizationFits(html) ||
        html.trim().isEmpty ||
        (sources != null &&
            (sources is! List ||
                sources.length > 64 ||
                sources.any((n) => n is! int || n < 1)))) {
      throw const FormatException(
          'Use a short title, text answer, local HTML up to 256 KiB and optional positive source numbers. '
          'If the view is too large, answer in plain text.');
    }
  }

  @override
  JsonMap run(JsonMap input) {
    if (!SessionTools(sessionId).enabled.contains(id)) {
      throw StateError('Visualization disabled.');
    }
    validate(input);
    // The isolated viewer drops these dependencies. Tell the model while
    // it can still correct its work, before accepting a dead control.
    final document = html.parse(input['html'] as String);
    for (final element in document.querySelectorAll('*')) {
      if ((element.localName == 'script' &&
              (element.attributes.containsKey('src') ||
                  element.attributes.containsKey('href') ||
                  element.attributes['type'] == 'module')) ||
          element.attributes.keys.any(
              (key) => key is String && key.toLowerCase().startsWith('on'))) {
        throw const FormatException(
            'Offline view cannot use external scripts, modules or inline event attributes. '
            'Use a plain input and output with addEventListener in a final inline script. '
            'Omit third-party charts.');
      }
    }
    return const {'accepted': true};
  }
}

final visualizationToolDefinition = AiToolDefinition(
  id: VisualizationTool.id,
  displayNameBuilder: (l) => l.aiVisualizationName,
  descriptionBuilder: (l) => l.aiVisualizationDescription,
  agentDescription: 'Offer an interactive chart, diagram, or demonstration.',
  build: (context) => VisualizationTool(context.sessionId).tool,
);
