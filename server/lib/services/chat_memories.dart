import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:anx_sync_core/chat_transcript.dart' show estimateChatTokens;

import '../db/cloud_database.dart';

/// Personal memory is independent of permission to manage it. Never upgrade
/// legacy extraction-only consent to permission to share the whole library.
class MemoryAccess {
  MemoryAccess(this.db, this.session);
  final CloudDatabase db;
  final String? session;
  String? _sessionChange;
  String? _extractionSettings;

  Map _read(String key) {
    final row = db.db.select(
        'SELECT state_value FROM web_state WHERE state_key=?',
        [key]).firstOrNull;
    if (row == null) return const {};
    final value = jsonDecode(row['state_value'] as String);
    if (value is! Map) throw const FormatException();
    return value;
  }

  bool allowed({required bool attach, String? webExtractionRules}) {
    try {
      final global = _read('auto-memory-v1');
      final local =
          session == null ? const {} : _read('chat-tools-v1.$session');
      final choice = local['memoryAgent'];
      if (choice == 'off') return false;
      // Restoring a session choice authorizes a new question, not an
      // already-running one whose access was revoked in another browser.
      final changes = local['changes'];
      final stamp = jsonEncode(changes is Map ? changes['auto_memory'] : null);
      _sessionChange ??= stamp;
      if (stamp != _sessionChange) return false;
      // A rules or extraction-route edit only affects automatic saving.
      if (webExtractionRules != null) {
        if ((global['rules'] ?? '') != webExtractionRules) return false;
        final settings = jsonEncode(
            [global['route'], global['effort'], choice, local['memoryEffort']]);
        _extractionSettings ??= settings;
        if (settings != _extractionSettings) return false;
      }
      if (choice == 'all') return true;
      if (attach)
        return global['enabled'] == true && global['attachAll'] == true;
      // Preserve explicit extraction requests by older non-Web clients.
      return choice is String && choice.isNotEmpty ||
          global['enabled'] == true ||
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
      final state = row['state_value'];
      if (state != null) {
        final flags = jsonDecode(state as String);
        if (flags is! Map || flags['paused'] == true) continue;
      }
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
