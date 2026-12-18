import 'dart:convert';

import 'package:html/parser.dart' as html;

import '../session_tools.dart';
import 'ai_tool_registry.dart';
import 'base_tool.dart';

/// The model can describe a view but cannot make the reader open it. Only a
/// successful tool event carries a document. The receipt is deliberately tiny.
class VisualizationTool extends RepositoryTool<JsonMap, JsonMap> {
  static const id = 'render_visualization';
  static const maxBytes = 256 * 1024;
  final String? sessionId;

  VisualizationTool(this.sessionId)
      : super(
          name: id,
          description:
              'Call this tool before explaining when the reader wants to vary inputs, '
              'explore a relationship or try an interactive example. Skip simple facts. '
              'Use established facts. Include a short text answer outside the view. '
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
            'required': ['title', 'html'],
            'additionalProperties': false,
          },
        );

  @override
  JsonMap parseInput(JsonMap json) => json;

  static void validate(JsonMap input) {
    final title = input['title'];
    final html = input['html'];
    final sources = input['sources'];
    if (input.keys
            .any((key) => !const {'title', 'html', 'sources'}.contains(key)) ||
        title is! String ||
        title.trim().isEmpty ||
        title.length > 160 ||
        html is! String ||
        html.length > maxBytes ||
        html.trim().isEmpty ||
        utf8.encode(html).length > maxBytes ||
        (sources != null &&
            (sources is! List ||
                sources.length > 64 ||
                sources.any((n) => n is! int || n < 1)))) {
      throw const FormatException(
          'Expected a short title, self-contained HTML and optional positive source numbers.');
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
