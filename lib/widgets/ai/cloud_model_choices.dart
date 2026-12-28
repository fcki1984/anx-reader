import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';

/// Global task settings have a single model in managed libraries. Temporary
/// chat overrides and independent libraries use their own model pickers.
Map<AiRoute, String> cloudModelChoices(
    L10n l, Map<AiRoute, String> choices, AiRoute? shared,
    {bool managed = false}) {
  if (!managed) return choices;
  final label = choices[shared];
  if (shared == null || label == null) return {};
  return {shared: '${l.aiCloudTaskDefault} · $label'};
}
