import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reading_persona.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/reading_skill.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:uuid/uuid.dart';

typedef CatalogDraft = ({String name, String body});

/// Store only a role ID so edits apply to later turns. A deleted role falls
/// back to the reader's default without copying the old instructions.
class SessionRole {
  SessionRole(this.id);
  final String? id;
  static const _prefix = 'localReadingSkill.sessionRole.';
  String get _key => '$_prefix$id';

  String? get selection => id == null ? null : Prefs().prefs.getString(_key);
  AiReadingPersona? get _preset {
    final role = selection;
    if (role == null) return null;
    return AiReadingPersona.values.where((p) => p.code == role).firstOrNull;
  }

  CatalogItem? get _custom {
    final role = selection;
    if (role == null) return null;
    return CompanionCatalog.items(skill: false)
        .where((item) => item.id == role)
        .firstOrNull;
  }

  String get instruction =>
      _preset?.systemInstruction ??
      _custom?.body ??
      CompanionCatalog.roleInstruction;
  String label(L10n l) =>
      _preset?.label(l) ?? _custom?.name ?? CompanionCatalog.roleLabel(l);

  Future<void> select(String? role, {bool fromCloud = false}) async {
    if (id == null || id!.isEmpty) throw StateError('Missing session');
    if (role == null) {
      await Prefs().prefs.remove(_key);
    } else {
      await Prefs().prefs.setString(_key, role);
    }
    if (!fromCloud) {
      SyncDirtyTracker.instance.markAiHistoryDirty(scheduleDebouncedSync: true);
    }
  }

  static Future<void> clearAll() async {
    final prefs = Prefs().prefs;
    for (final key
        in prefs.getKeys().where((k) => k.startsWith(_prefix)).toList()) {
      await prefs.remove(key);
    }
  }
}

class CatalogItem {
  const CatalogItem._(
      this.id, this.skill, this.current, this.enabled, this.previous);

  final String id;
  final bool skill;
  final CatalogDraft current;
  final bool enabled;
  final CatalogDraft? previous;

  String get name => current.name;
  String get body => current.body;

  String get _encoded => jsonEncode({
        'skill': skill,
        'name': name,
        'body': body,
        'enabled': enabled,
        if (previous != null)
          'previous': {'name': previous!.name, 'body': previous!.body},
      });

  Future<void> setEnabled(bool value) => CompanionCatalog.save(
      skill: skill, draft: current, original: this, enabled: value);

  Future<void> restore() =>
      CompanionCatalog.save(skill: skill, draft: previous!, original: this);
}

/// Selection and activation remain local. The built-in persona setting stays
/// intact so removing a selected custom role falls back to the reader’s choice.
abstract final class CompanionCatalog {
  static const _prefix = 'localReadingSkill.catalog.';
  static const _selection = 'localReadingSkill.selectedRole';

  static List<CatalogItem> items({required bool skill, bool strict = false}) {
    final prefs = Prefs().prefs;
    final result = <CatalogItem>[];
    for (final key in prefs.getKeys().where((k) => k.startsWith(_prefix))) {
      try {
        final data = jsonDecode(prefs.getString(key)!);
        if (data['skill'] != skill) continue;
        final previous = data['previous'];
        result.add(CatalogItem._(
          key.substring(_prefix.length),
          skill,
          draft(data['name'], data['body']),
          data['enabled'] == true,
          previous == null ? null : draft(previous['name'], previous['body']),
        ));
      } catch (_) {
        if (strict) rethrow;
        // A single unreadable entry must not block chat or hide other entries.
      }
    }
    return result..sort((a, b) => a.name.compareTo(b.name));
  }

  // A downloaded skill never opts the reader into running new instructions.
  static Future<void> applyDefinition(
      String id, bool skill, CatalogDraft? content,
      {void Function(CatalogItem? current)? checkCurrent}) async {
    final prefs = Prefs().prefs;
    final old = items(skill: skill, strict: true)
        .where((item) => item.id == id)
        .firstOrNull;
    if (old == null && prefs.containsKey(_prefix + id)) {
      throw StateError('Wrong catalog type');
    }
    checkCurrent?.call(old);
    if (content == null) {
      if (old != null) await delete(old);
      return;
    }
    // Both the name offered to the model and the instructions it may load
    // belong to the reviewed version. Replaying a definition must preserve
    // the local choice and its undo history, even in a mixed sync batch.
    if (old?.current == content) return;
    final item = CatalogItem._(
        id, skill, content, !skill && (old?.enabled ?? false), old?.current);
    if (!await prefs.setString(_prefix + id, item._encoded)) {
      throw StateError('Catalog write failed');
    }
  }

  static CatalogDraft draft(Object? name, Object? body) {
    if (name is! String ||
        body is! String ||
        name.trim().isEmpty ||
        name.trim().length > 80 ||
        name.trim().contains(RegExp(r'[\r\n]')) ||
        body.trim().isEmpty ||
        body.trim().length > 8000) {
      throw const FormatException(
          'Expected a short name and non-empty instructions');
    }
    return (name: name.trim(), body: body.trim());
  }

  static void _checkCurrent(CatalogItem original) {
    if (Prefs().prefs.getString(_prefix + original.id) != original._encoded) {
      throw StateError('The item has changed. Review it again.');
    }
  }

  static Future<void> save(
      {required bool skill,
      required CatalogDraft draft,
      CatalogItem? original,
      bool? enabled}) async {
    final content = CompanionCatalog.draft(draft.name, draft.body);
    if (original != null) {
      _checkCurrent(original);
      if (original.skill != skill) throw StateError('Wrong item type');
    }
    if (items(skill: skill)
        .any((e) => e.id != original?.id && e.name == content.name)) {
      throw ArgumentError('Duplicate name');
    }
    final item = CatalogItem._(
      original?.id ?? const Uuid().v4(),
      skill,
      content,
      enabled ?? original?.enabled ?? true,
      original?.current == content ? original?.previous : original?.current,
    );
    if (!await Prefs().prefs.setString(_prefix + item.id, item._encoded)) {
      throw StateError('Could not save');
    }
    SyncDirtyTracker.instance.scheduleSettingsCheck();
  }

  static Future<void> delete(CatalogItem item) async {
    _checkCurrent(item);
    final prefs = Prefs().prefs;
    if (!await prefs.remove(_prefix + item.id)) {
      throw StateError('Could not delete');
    }
    SyncDirtyTracker.instance.scheduleSettingsCheck();
    if (prefs.getString(_selection) == item.id) await prefs.remove(_selection);
  }

  static CatalogItem? get selectedRole {
    final id = Prefs().prefs.getString(_selection);
    if (id == null) return null;
    return items(skill: false).where((e) => e.id == id).firstOrNull;
  }

  static String get roleInstruction =>
      selectedRole?.body ?? Prefs().aiReadingPersona.systemInstruction;

  static String roleLabel(L10n l) =>
      selectedRole?.name ?? Prefs().aiReadingPersona.label(l);

  static Future<void> selectRole(CatalogItem role) async {
    if (role.skill) throw ArgumentError('Expected a role');
    _checkCurrent(role);
    if (!await Prefs().prefs.setString(_selection, role.id)) {
      throw StateError('Could not select role');
    }
  }

  static Future<void> selectPreset(AiReadingPersona persona) async {
    await Prefs().prefs.remove(_selection);
    Prefs().aiReadingPersona = persona;
  }

  static String skillLabel(String id, L10n l) =>
      ReadingSkill.values.where((e) => e.name == id).firstOrNull?.label(l) ??
      items(skill: true).where((e) => e.id == id).firstOrNull?.name ??
      l.aiSkills;

  static Map<String, CatalogDraft> get activeSkills => {
        for (final skill in ReadingSkill.values)
          skill.name: (name: skill.applies, body: skill.procedure),
        for (final item in items(skill: true))
          if (item.enabled) item.id: item.current,
      };

  static String get skillNames => jsonEncode({
        for (final e in activeSkills.entries) e.key: e.value.name,
      });

  static Map<String, String> get methods => {
        for (final e in activeSkills.entries) e.key: e.value.body,
      };
}

/// A one-off request without tools, history or automatic access to book text.
class CatalogAssistant {
  CatalogAssistant(this.isCurrent);
  final bool Function() isCurrent;
  final _runner = CancelableLangchainRunner();

  void cancel() => _runner.cancel();

  Future<String> trySkill({
    required String locale,
    required String method,
    required String sample,
  }) =>
      _send(
          'Use the supplied reading method on the sample. Reply in $locale. Use only the sample. No external actions or invented sources.',
          {'body': method, 'request': sample});

  Future<String> _send(String instructions, Map<String, String> data) async {
    try {
      final response = await aiGenerateStream([
        ChatMessage.system(instructions),
        ChatMessage.humanText(jsonEncode(data)),
      ], runner: _runner, isCurrent: isCurrent)
          .last
          .timeout(const Duration(minutes: 2));
      final answer = splitReasoningEnvelope(response).answerContent.trim();
      if (answer.isEmpty || answer.contains('<think>')) {
        throw const FormatException();
      }
      return answer;
    } finally {
      cancel();
    }
  }
}
