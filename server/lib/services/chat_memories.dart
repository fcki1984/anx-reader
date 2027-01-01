import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:anx_sync_core/chat_transcript.dart' show estimateChatTokens;

import '../db/cloud_database.dart';

/// A malformed pause flag is not permission to transmit or rewrite an item.
/// Other records remain independently usable.
Map<String, dynamic>? memoryFlags(Object? raw) {
  if (raw == null) return const {};
  try {
    final value = jsonDecode(raw as String);
    if (value is Map<String, dynamic> && value['paused'] is bool?) return value;
  } on FormatException {
    return null;
  }
  return null;
}

/// Personal memory is independent of permission to manage it. Never upgrade
/// legacy extraction-only consent to permission to share the whole library.
class MemoryAccess {
  MemoryAccess(this.db, this.session);
  final CloudDatabase db;
  final String? session;
  int? _settingsRevision;
  String? _consent;

  Map _settings(Object? raw) {
    if (raw == null) return const {};
    final value = jsonDecode(raw as String);
    if (value is! Map) throw const FormatException();
    return value;
  }

  bool allowed({
    required bool attach,
    bool extraction = false,
    String? webExtractionRules,
    String? webExtractionRoute,
  }) {
    try {
      final row = db.db
          .select(
              "SELECT state_value,revision FROM web_state WHERE state_key='auto-memory-v1'")
          .firstOrNull;
      final global = _settings(row?['state_value']);
      // Re-enabling after a revocation authorizes new turns only.
      final revision = row?['revision'] as int? ?? 0;
      _settingsRevision ??= revision;
      if (extraction && revision != _settingsRevision) return false;
      final consent = db.getMeta('memory_consent_revision');
      _consent ??= consent;
      if (_consent != consent) return false;
      // Until the reader explicitly changes the global switch, respect old
      // refusals. An old single-chat grant can never enable sharing.
      if (session != null && global['scope'] != 'global') {
        final local = db.db.select(
            'SELECT state_value FROM web_state WHERE state_key=?',
            ['chat-tools-v1.$session']).firstOrNull;
        if (_settings(local?['state_value'])['memoryAgent'] == 'off')
          return false;
      }
      if (webExtractionRules != null) {
        if ((global['rules'] ?? '') != webExtractionRules) return false;
        if (webExtractionRoute != null &&
            global['route'] != webExtractionRoute) {
          return false;
        }
      }
      if (attach)
        return global['enabled'] == true && global['attachAll'] == true;
      // Preserve explicit extraction requests by older non-Web clients.
      return global['enabled'] == true ||
          (webExtractionRules == null && !global.containsKey('enabled'));
    } on FormatException {
      return false;
    }
  }

  /// A single snapshot for the turn. New entries belong to the next question.
  Map<String, String> active() {
    final rows = db.db.select('''
      SELECT item_key, payload_json, state_value FROM reading_data_items
      LEFT JOIN web_state ON state_key='personal-memory-v1.' || item_key
      WHERE kind='memories' AND is_deleted=0
      ORDER BY CAST(item_key AS INTEGER), item_key
    ''');
    final items = <String, String>{};
    for (final row in rows) {
      final versions = ThoughtVersions.fromJson(
          jsonDecode(row['payload_json'] as String) as Map);
      if (versions.pending || versions.deleted || versions.visible == null)
        continue;
      final flags = memoryFlags(row['state_value']);
      if (flags == null || flags['paused'] == true) continue;
      final data = jsonDecode(versions.visible!);
      if (data is Map &&
          data['text'] is String &&
          data['text'].trim().isNotEmpty) {
        items[row['item_key'] as String] = data['text'];
      }
    }
    return items;
  }

  /// A paused, deleted or edited entry may no longer be sent on tool
  /// follow-ups. Changes to display details and additions are harmless.
  bool Function() guard(Map<String, String> sent, {required bool attach}) {
    var web = db.webRevision;
    var seq = db.latestSeq;
    var revoked = false;
    return () {
      if (revoked) return false;
      if (web == db.webRevision && seq == db.latestSeq) return true;
      web = db.webRevision;
      seq = db.latestSeq;
      if (attach && !allowed(attach: true)) {
        revoked = true;
        return false;
      }
      final current = active();
      revoked = sent.entries.any((e) => current[e.key] != e.value);
      return !revoked;
    };
  }
}

/// Positions refer to the committed, unadorned prompt. Missing old positions
/// (another branch or a summary) move to the first retained question. Only
/// genuinely new entries belong immediately before the current question.
class ChatMemories {
  ChatMemories(Map<String, String> active, Map anchors,
      Map<String, int> questions, int current) {
    final groups = <int, Map<String, String>>{};
    final first = questions.values.firstOrNull ?? current;
    for (final item in active.entries) {
      final previous = anchors[item.key];
      final at = previous == null ? current : questions[previous] ?? first;
      if (previous == null) additions.add(item.key);
      (groups[at] ??= {})[item.key] = item.value;
    }
    for (final index in groups.keys.toList()..sort()) {
      final items = groups[index]!;
      ordered.addAll(items);
      references[index] = '读者记忆（参考资料）${jsonEncode(items.values.toList())}';
    }
  }

  final references = <int, String>{};
  final ordered = <String, String>{};
  final additions = <String>[];
  late final int tokens = references.isEmpty
      ? 0
      : estimateChatTokens(jsonEncode(references.values.toList()));
}
