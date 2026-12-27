import 'dart:convert';

import '../session_tools.dart';
import '../visualization_document.dart';
import 'ai_tool_registry.dart';
import 'base_tool.dart';

/// The model can describe a view but cannot make the reader open it. Only a
/// successful tool event carries a document. The receipt is deliberately tiny.
class VisualizationTool extends RepositoryTool<JsonMap, JsonMap> {
  static const id = 'render_visualization';
  static const maxBytes = visualizationMaxBytes;
  final String? sessionId;

  VisualizationTool(this.sessionId)
      : super(
          name: id,
          description: VisualizationInput.description,
          inputJsonSchema: VisualizationInput.schema,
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

  static String? textFromInput(JsonMap input) =>
      VisualizationInput.textFromInput(input);
  static String legacyText(String source) =>
      VisualizationInput.legacyText(source);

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

  static void validate(JsonMap input) => VisualizationInput.validate(input);

  @override
  JsonMap run(JsonMap input) {
    if (!SessionTools(sessionId).enabled.contains(id)) {
      throw StateError('Visualization disabled.');
    }
    VisualizationInput.validateMarkup(input);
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
