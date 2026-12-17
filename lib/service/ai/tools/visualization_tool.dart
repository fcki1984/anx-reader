import 'dart:convert';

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
              'Offer a self-contained interactive view when it helps understanding, '
              'even without a request for a diagram. Skip for simple facts. '
              'Use only established facts. Also answer in normal text with citations. '
              'Offline HTML, CSS, SVG, optional classic inline JS at the end. '
              'Use getElementById/querySelector, addEventListener, textContent, '
              'value, checked, style, classList, setAttribute or canvas 2D. '
              'No innerHTML, on* attributes, forms, links, libraries or network. '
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
