import 'dart:math' as math;

import 'conversation_codec.dart';

/// Use the same projection as the transcript, including legacy message IDs.
/// A summary, receipt, memory, attachment or hidden model field is never a
/// searchable body. Parent indices still count the hidden tool envelopes.
Iterable<Document> conversationHits(Document row, String query,
    {String? title, int revision = 0}) sync* {
  final needle = query.trim();
  if (needle.isEmpty) return;
  final parents = <int>[];
  final turns = <int>[];
  final siblings = <int, int>{};
  final literal =
      RegExp(RegExp.escape(needle), caseSensitive: false, unicode: true);
  final words = RegExp(r'[\p{L}\p{M}\p{N}_]+', unicode: true)
      .allMatches(needle)
      .map((m) => RegExp.escape(m[0]!))
      .toSet();
  final terms = words.length > 1
      ? RegExp(words.join('|'), caseSensitive: false, unicode: true)
      : null;
  final all = words.map((w) => RegExp(w, caseSensitive: false, unicode: true));

  Iterable<Document> matches(String body, Document location) sync* {
    if (body.isEmpty) return;
    // Keep multi-word queries useful when words aren't contiguous. Requiring
    // them on one message prevents a match assembled from unrelated branches.
    final pattern = literal.hasMatch(body)
        ? literal
        : terms != null && all.every((term) => term.hasMatch(body))
            ? terms
            : null;
    if (pattern == null) return;
    for (final m in pattern.allMatches(body)) {
      var left = math.max(0, m.start - 56);
      var right = math.min(body.length, m.end + 56);
      if (left > 0 && _trail(body.codeUnitAt(left))) left--;
      if (right < body.length && _trail(body.codeUnitAt(right))) right++;
      yield {
        ...location,
        'start': m.start,
        'end': m.end,
        'pre': body.substring(left, m.start),
        'match': m[0]!,
        'post': body.substring(m.end, right),
      };
    }
  }

  final Document view;
  try {
    view = ConversationCodec.web(row, revision);
  } on Object {
    // An unreadable legacy payload must not abort searches of the other
    // sessions. Only its separately stored public title is still trustworthy.
    if (title != null) yield* matches(title, {});
    return;
  }
  final messages = (view['messages'] as List).cast<Document>();
  yield* matches(title ?? view['customTitle'] ?? view['title'] ?? '', {});
  for (final tag in (view['customTags'] ?? view['generatedTags'] ?? const [])
      .whereType<String>()) {
    yield* matches(tag, {});
  }
  for (final (i, message) in messages.indexed) {
    final parent = (message['parent'] ?? i - 1) as int;
    if (parent >= i || parent < -1) return;
    final visible = parent >= 0 && messages[parent]['internal'] == true
        ? parents[parent]
        : parent;
    parents.add(visible);
    final user = message['role'] == 'user';
    turns.add((visible < 0 ? 0 : turns[visible]) + (user ? 1 : 0));
    if (message['internal'] == true) continue;
    final version =
        siblings.update(visible, (count) => count + 1, ifAbsent: () => 1);
    yield* matches(message['content'], {
      'role': message['role'],
      'messageId': message['id'],
      if (!user) 'answerId': message['id'],
      if (turns[i] > 0) 'turn': turns[i],
      'version': version,
    });
  }
}

bool _trail(int code) => code >= 0xdc00 && code <= 0xdfff;
