import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import 'api_helpers.dart';

/// One collection per library, never per browser or visit. Authentication,
/// originals, OCR, shared preferences and provider credentials have separate
/// owners. Only the Web-specific choices and text drafts below belong here.
class WebStateRoutes {
  WebStateRoutes(this.db, this.events);

  final CloudDatabase db;
  final CloudEventBus events;

  Router get router => Router()
    ..get('/api/web/state', _read)
    ..patch('/api/web/state', _patch);

  Response _read(Request req) {
    if (!_webVisit(req)) return _wrongVisit();
    final cursor = int.tryParse(req.url.queryParameters['since'] ?? '');
    final revision = db.webRevision;
    final deleted = int.tryParse(db.getMeta('web_last_delete')) ?? 0;
    // Never retain deleted drafts just to provide a delta. Older readers
    // replace their view after a deletion, including session cleanup.
    final full = cursor == null || cursor < deleted || cursor > revision;
    final rows = db.db.select(
      'SELECT state_key,state_value FROM web_state WHERE revision > ?',
      [full ? -1 : cursor],
    );
    return jsonOk({
      'revision': revision,
      'full': full,
      'entries': {for (final row in rows) row['state_key']: row['state_value']},
    });
  }

  bool _webVisit(Request req) {
    final owner = requirePrincipal(req);
    return owner.viaCookie && req.headers['x-anx-device'] == owner.deviceId;
  }

  Response _wrongVisit() => jsonError(403, 'web_only', '请从当前云书库页面打开。');

  Future<Response> _patch(Request req) async {
    if (!_webVisit(req)) return _wrongVisit();
    // The Web client batches ordinary edits by encoded size. One long draft
    // and its previous version still have to be compared in one transaction.
    final Object? raw;
    try {
      // Decode incrementally to avoid holding another complete copy of the
      // request while validating and writing a large draft.
      // A real HttpRequest yields Uint8List chunks. Bind the decoder to
      // that stream without narrowing the decoder's List<int> input type.
      final body = await json.decoder.bind(utf8.decoder.bind(req.read())).single;
      if (body is! Map) return _invalid();
      raw = body['updates'];
    } on FormatException {
      return _invalid();
    }
    if (raw is! List || raw.isEmpty) return _invalid();
    final edits = <String, _Edit>{};
    for (final update in raw) {
      if (update is! Map ||
          update['key'] is! String ||
          !update.containsKey('previous') ||
          !update.containsKey('value') ||
          update['previous'] is! String? ||
          update['strict'] is! bool? ||
          update['value'] is! String?) {
        return _invalid();
      }
      final key = update['key'] as String;
      final value = update['value'] as String?;
      final previous = update['previous'] as String?;
      if (key.isEmpty || edits.containsKey(key)) return _invalid();
      try {
        edits[key] = _Edit(
            previous, value, _session(key, value), update['strict'] == true);
      } on FormatException {
        return _invalid();
      }
    }

    int? published;
    final response = await db.writeTxn(() {
      final base = db.webRevision;
      final reply = <String, String?>{};
      final changes = <String, String?>{};
      var memoryConsentChanged = false;
      for (final MapEntry(key: key, value: edit) in edits.entries) {
        final rows = db.db.select(
            'SELECT state_value FROM web_state WHERE state_key=?', [key]);
        final current =
            rows.isEmpty ? null : rows.first['state_value'] as String;
        var proposed = edit.value;
        if (proposed != null &&
            edit.session != null &&
            db.db.select(
                'SELECT 1 FROM ai_sessions WHERE session_id=? AND is_deleted=0',
                [edit.session]).isEmpty) {
          // A closing editor cannot recreate a deleted session or its grants.
          if (!_cursor(key)) return _conflict();
          proposed = current;
        }
        // A lost response can be followed by another tab sending this exact
        // new draft. An empty slot in that case is not the original empty base.
        if (edit.strict &&
            current == null &&
            proposed != null &&
            key.startsWith('draft.') &&
            _wasSent(key, proposed)) {
          return _conflict();
        }
        if (proposed != current && current != edit.previous) {
          // After a lost receipt a second merge could double count an edit
          // or revive a consumed draft. Only its exact base may be retried.
          if (edit.strict) return _conflict();
          // The previous draft was consumed by an accepted chat just
          // before this tab saved its next edit. Only that exact, different
          // follow-up can occupy an empty slot. Never revive deleted drafts.
          final afterSend = current == null && proposed != null &&
              edit.previous != null && proposed != edit.previous &&
              key.startsWith('draft.') && _wasSent(key, edit.previous!);
          if (afterSend) {
            proposed = edit.value;
          } else if (_cursor(key)) {
            proposed = current;
          } else {
            proposed = _merge(key, edit.previous, proposed, current);
            if (proposed == null) return _conflict();
          }
        }
        // A rule or model edit alone cannot extend an existing permission.
        if (key == 'auto-memory-v1' && proposed != current) {
          final before = _settings(current), after = _settings(proposed);
          // A rule or extractor change cancels maintenance only. Track
          // permission changes separately, including off then on between
          // two checks of an already running conversation.
          memoryConsentChanged = before['enabled'] != after['enabled'] ||
              before['attachAll'] != after['attachAll'];
          if (before['scope'] != 'global' && after['scope'] == 'global' &&
              before['enabled'] == after['enabled'] &&
              before['attachAll'] == after['attachAll']) {
            return _conflict();
          }
        }
        // A pre-upgrade tab editing tools must not withdraw a previous
        // refusal. Only the library setting can supersede that refusal.
        if (key.startsWith('chat-tools-v1.') &&
            _settings(current)['memoryAgent'] == 'off' &&
            _settings(proposed)['memoryAgent'] != 'off') {
          final global = db.db.select(
              "SELECT state_value FROM web_state WHERE state_key='auto-memory-v1'")
              .firstOrNull;
          if (_settings(global?['state_value'])['scope'] != 'global') {
            return _conflict();
          }
        }
        reply[key] = proposed;
        if (proposed != current) changes[key] = proposed;
      }

      // Validate the entire batch before changing any rows.
      if (changes.isNotEmpty) {
        final revision = base + 1;
        db.setMeta('web_revision', '$revision');
        if (memoryConsentChanged) {
          db.setMeta('memory_consent_revision', '$revision');
        }
        for (final MapEntry(key: key, value: value) in changes.entries) {
          if (key.startsWith('draft.')) {
            db.db.execute('DELETE FROM web_sent_drafts WHERE state_key=?',[key]);
          }
          if (value == null) {
            db.db.execute('DELETE FROM web_state WHERE state_key=?', [key]);
            db.setMeta('web_last_delete', '$revision');
          } else {
            db.db.execute('''
              INSERT OR REPLACE INTO web_state
                (state_key,state_value,revision,session_id) VALUES (?,?,?,?)
            ''', [key, value, revision, edits[key]!.session]);
          }
        }
        published = revision;
      }
      return jsonOk({
        'revision': published ?? base,
        'baseRevision': base,
        'entries': reply
      });
    });
    if (published != null) {
      final tab = req.headers['x-anx-tab'] ?? '';
      events.publishWebState(
          published!, RegExp(r'^[0-9a-f]{32}$').hasMatch(tab) ? tab : null);
    }
    return response;
  }

  bool _wasSent(String key, String text) {
    final row = db.db.select(
        'SELECT digest FROM web_sent_drafts WHERE state_key=?', [key]).firstOrNull;
    return row != null && row['digest'] == sha256.convert(utf8.encode(text)).toString();
  }

  Response _invalid() => jsonError(400, 'invalid_web_state', '设置或草稿格式无效。');
  Response _conflict() =>
      jsonError(409, 'web_state_changed', '另一页面已更新内容，请重新读取。');
}

class _Edit {
  const _Edit(this.previous, this.value, this.session, this.strict);
  final bool strict;
  final String? previous;
  final String? value;
  final String? session;
}

Map _settings(String? raw) {
  if (raw == null) return const {};
  try {
    final settings = jsonDecode(raw);
    return settings is Map ? settings : const {};
  } on FormatException {
    return const {};
  }
}

const _keys = {
  'tool-defaults-v1',
  'enabled-skills-v1',
  'autoCompact-v1',
  'chat.display',
  'localChatScene.enterSendsMessage',
  'turn-assistance-v1',
  'auto-memory-v1',
  'personal-memory-report-v1',
  'display-rule-order',
  'selection-actions.v1',
  'selection-search-engine',
  'selection-search-templates',
  'speech.voice',
  'speech.volume',
  'speech.cacheMiB',
  'pdf-ocr-default',
  'ai-scene-off-v1.chat',
  'ai-scene-off-v1.inline',
  'ai-scene-off-v1.translate',
  'ai-scene-off-v1.ocr',
  'ai-scene-off-v1.title',
};
const _prefixes = {
  'chat-draft-model-v1.',
  'personal-memory-v1.',
  'pending-personal-merge.',
  'catalog-previous.',
  'display-rule:',
  'epub-translation:',
  'epub-outline:',
  'epub-reference:',
  'bookChapter.',
  'pdf-display.',
  'comic-display.',
};
const _sessionPrefixes = {
  'localChatPins.',
  'autoCompact-session-v1.',
  'autoCompact-result-v1.',
  'chat-choice-v1.',
  'chat-tools-v1.',
  'personal-memory-last.',
};
bool _cursor(String key) =>
    key == 'chat.active-tab' ||
    key.startsWith('chat.last.') ||
    key.startsWith('chat.position.') ||
    key.startsWith('bookChapter.') ||
    key.startsWith('epub-reference:');

String? _session(String key, String? value) {
  const bad = FormatException('Unknown Web setting');
  if (key == 'speech.cacheMiB' && value != null) {
    final limit = int.tryParse(value);
    if (limit == null || limit < 0 || limit > 9007199254740991 ||
        !RegExp(r'^\d+$').hasMatch(value)) throw bad;
  }
  if (_keys.contains(key)) return null;
  for (final prefix in _prefixes) {
    if (key.startsWith(prefix) && key.length > prefix.length) return null;
  }
  String? id(Object? raw) {
    if (raw is! String) throw bad;
    return raw.isEmpty ? null : raw;
  }

  if (key.startsWith('chat.last.')) return id(value ?? '');
  if (key == 'chat.active-tab') {
    if (value == null) return null;
    final tab = jsonDecode(value);
    if (tab is! Map || tab['bookKey'] is! String) throw bad;
    return id(tab['id']);
  }
  for (final prefix in _sessionPrefixes) {
    if (key.startsWith(prefix))
      return id(key.substring(prefix.length)) ?? (throw bad);
  }
  for (final prefix in ['chat.position.', 'chat-materials-v1.', 'draft.']) {
    if (!key.startsWith(prefix)) continue;
    final suffix = key.substring(prefix.length);
    final parts = jsonDecode(prefix == 'draft.'
        ? suffix.replaceFirst(RegExp(r':\d+-\d+-\d+-\d+$'), '')
        : suffix);
    if (parts is! List || parts.length < 2) throw bad;
    if (prefix != 'draft.') return id(parts.first);
    return switch (parts.first) {
      'ai' || 'ai-choice' || 'edit-question' => id(parts[1]),
      'annotation' ||
      'edit' ||
      'edit-reference' ||
      'conflict' ||
      'pdf-ocr' =>
        null,
      _ => throw bad,
    };
  }
  throw bad;
}

// Only independent fields may merge. Never marry two drafts, guess a
// permission, or use a client clock to decide which change won.
String? _merge(
    String key, String? previous, String? proposed, String? current) {
  if (proposed == null || current == null) return null;
  if (!const {
        'tool-defaults-v1',
        'chat.display',
        'enabled-skills-v1',
        'selection-actions.v1',
        'auto-memory-v1',
        'turn-assistance-v1',
        'personal-memory-report-v1',
      }.contains(key) &&
      !key.startsWith('chat-tools-v1.') &&
      !key.startsWith('pdf-display.') &&
      !key.startsWith('comic-display.')) return null;
  try {
    final before = jsonDecode(previous ?? '{}');
    final after = jsonDecode(proposed);
    final live = jsonDecode(current);
    if (before is! Map || after is! Map || live is! Map) return null;
    if (key == 'personal-memory-report-v1') {
      final merged = {...after};
      for (final field in [
        'calls',
        'inputTokens',
        'outputTokens',
        'cacheReadTokens'
      ]) {
        final a = after[field], b = live[field], c = before[field] ?? 0;
        if (a is int && b is int && c is int && a >= c && b >= c) {
          merged[field] = a + b - c;
        } else {
          merged.remove(field);
        }
      }
      return merged.containsKey('calls') ? jsonEncode(merged) : null;
    }
    final merged = _fields(before, after, live,
        stamps: key == 'tool-defaults-v1' || key.startsWith('chat-tools-v1.'));
    return merged == null ? null : jsonEncode(merged);
  } on FormatException {
    return null;
  }
}

Map? _fields(Map before, Map after, Map live, {bool stamps = false}) {
  final result = {...live};
  const equal = DeepCollectionEquality();
  bool same(Map a, Map b, Object? key) =>
      a.containsKey(key) == b.containsKey(key) && equal.equals(a[key], b[key]);
  for (final name in {...before.keys, ...after.keys}) {
    if (same(before, after, name) || same(after, live, name)) continue;
    if (!same(before, live, name)) {
      if (stamps && name == 'changes') {
        final a = before[name] ?? const {}, b = after[name], c = live[name];
        if (a is Map && b is Map && c is Map) {
          final changes = _fields(a, b, c);
          if (changes == null) return null;
          result[name] = changes;
          continue;
        }
      }
      return null;
    }
    if (after.containsKey(name)) {
      result[name] = after[name];
    } else {
      result.remove(name);
    }
  }
  return result;
}
