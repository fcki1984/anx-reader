import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';

/// Only decorate a model that this picker already considers usable. Opening
/// the list must not select a model or change a device's opt-in settings.
Map<AiRoute, String> cloudModelChoices(
    L10n l, Map<AiRoute, String> choices, AiRoute? recommended) {
  final label = choices[recommended];
  if (recommended == null || label == null) return choices;
  return {
    recommended: '${l.aiCloudRecommended} · $label',
    for (final entry in choices.entries)
      if (entry.key != recommended) entry.key: entry.value,
  };
}
