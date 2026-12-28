/// The same protocol decisions apply to the native SDK and the cloud reader.
/// Unknown gateway aliases can opt in to reasoning, as in the scene picker.
final _noEffort = RegExp(
  r'^(?:openai/)?(?:gpt-3\.5|gpt-4(?:o|\.1|\.5)?|text-embedding|o1-(?:mini|preview))(?:-|$)',
  caseSensitive: false,
);
final _reasoningModel = RegExp(
  r'^(?:openai/)?(?:o[1-9]\d*|gpt-5(?:\.\d+)?)(?:-|$)',
  caseSensitive: false,
);

bool supportsModelEffort(String protocol, String model) =>
    (protocol == 'openai' || protocol == 'responses') &&
    model.trim().isNotEmpty &&
    !_noEffort.hasMatch(model.trim());

bool usesCompletionTokens(String model, bool reasoning) =>
    reasoning || _reasoningModel.hasMatch(model.trim());

double? modelTemperature(String protocol, String model, num? value,
    {required bool reasoning}) {
  if (value == null || !value.isFinite || value < 0 || value > 2) return null;
  // Keep the existing Responses policy. Reasoning models may also reject
  // sampling parameters even if the request uses the model's default effort.
  if (protocol == 'responses' ||
      protocol == 'openai' && usesCompletionTokens(model, reasoning)) {
    return null;
  }
  return protocol == 'anthropic'
      ? value.clamp(0, 1).toDouble()
      : value.toDouble();
}

int modelReplyTokens(int window, int? requested, {required int automatic}) =>
    (requested ?? automatic).clamp(1, window ~/ 4);
