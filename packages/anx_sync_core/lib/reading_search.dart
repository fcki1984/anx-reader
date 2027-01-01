import 'dart:convert';

/// Keep the deployed native client's original decision format and limits.
({String? query, List<int> ids}) readSearchDecision(String raw, int count) {
  if (raw.length > 1024) throw const FormatException('Invalid decision');
  final decision = jsonDecode(raw);
  if (decision is Map &&
      decision['select'] is List &&
      (decision['select'] as List).length > 3) {
    throw const FormatException('Unknown evidence');
  }
  return parseSearchDecision(decision, count);
}

/// The worker can ask for another search or choose real candidates. It cannot
/// author citations, change the backend or select an invented source.
({String? query, List<int> ids}) parseSearchDecision(
    Object? decision, int count) {
  if (decision is! Map || decision.length != 1)
    throw const FormatException('Expected one decision');
  if (decision['query'] case String next)
    return (query: next.trim(), ids: const <int>[]);
  final ids = decision['select'];
  if (ids is! List ||
      ids.toSet().length != ids.length ||
      ids.any((i) => i is! int || i < 1 || i > count)) {
    throw const FormatException('Unknown evidence');
  }
  return (query: null, ids: List<int>.from(ids));
}
