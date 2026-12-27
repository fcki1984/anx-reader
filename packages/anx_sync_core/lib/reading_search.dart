import 'dart:convert';

/// The worker may ask for another search or choose existing evidence.
/// It cannot author citations or change the search backend.
({String? query, List<int> ids}) readSearchDecision(String raw, int count) {
  if (raw.length > 1024) throw const FormatException('Invalid decision');
  final decision = jsonDecode(raw);
  if (decision is! Map || decision.length != 1)
    throw const FormatException('Expected one decision');
  if (decision['query'] case String next)
    return (query: next.trim(), ids: const <int>[]);
  final ids = decision['select'];
  if (ids is! List ||
      ids.length > 3 ||
      ids.toSet().length != ids.length ||
      ids.any((i) => i is! int || i < 1 || i > count)) {
    throw const FormatException('Unknown evidence');
  }
  return (query: null, ids: List<int>.from(ids));
}
