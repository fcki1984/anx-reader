import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';

/// Local conversation restrictions never expand device permissions.
class SessionTools {
  SessionTools(this.id);
  final String? id;
  static const prefix = 'localChatTools.';
  static const proposalPrefix = '${prefix}proposal.';
  String get _key => '$prefix$id';
  Set<String> get _flags => id == null
      ? {}
      : (Prefs().prefs.getStringList(_key) ?? const <String>[]).toSet();
  String get _webFlag {
    final scope = TavilySettings.load().cloudScope;
    return scope == null ? '+web' : '+web.$scope';
  }

  static bool _isWeb(String flag) => flag == '+web' || flag.startsWith('+web.');
  bool get web => _flags.contains(_webFlag) && TavilySettings.load().available;
  bool get allOff => _flags.contains('-all');
  // Older chats could allow individual searches but refuse a full digest.
  bool get allowNotesDigest =>
      enabled.contains('notes_search') &&
      !_flags.contains('current_notes_digest') &&
      (Prefs()
              .prefs
              .getStringList('enabledAiTools')
              ?.contains('current_notes_digest') ??
          true);

  List<String> get enabled {
    final flags = _flags;
    if (flags.contains('-all')) return [];
    return Prefs().enabledAiToolIds.where((id) => !flags.contains(id)).toList();
  }

  Future<void> _flag(String name, bool on) async {
    if (id == null || id!.isEmpty) throw StateError('Missing conversation id');
    final flags = _flags;
    if (_isWeb(name)) flags.removeWhere(_isWeb);
    if (on) {
      flags.add(name);
    } else {
      flags.remove(name);
      if (name == 'notes_search') flags.remove('current_notes_digest');
    }
    if (flags.isEmpty) {
      await Prefs().prefs.remove(_key);
    } else {
      await Prefs().prefs.setStringList(_key, flags.toList());
    }
  }

  // A positive list prevents new skills from silently joining a restricted
  // chat. Null follows the local catalog. An empty set means none.
  static const _skills = '@skills';
  static const _skill = '@skill.';
  Set<String>? get skillIds {
    final flags = _flags;
    if (!flags.contains(_skills)) return null;
    return {
      for (final flag in flags)
        if (flag.startsWith(_skill)) flag.substring(_skill.length),
    };
  }

  Future<void> setSkillIds(Set<String>? ids) async {
    if (id == null || id!.isEmpty) throw StateError('Missing conversation id');
    final flags = _flags
      ..removeWhere((v) => v == _skills || v.startsWith(_skill));
    if (ids != null) {
      flags.add(_skills);
      flags.addAll(ids.map((value) => '$_skill$value'));
    }
    if (flags.isEmpty) {
      await Prefs().prefs.remove(_key);
    } else {
      await Prefs().prefs.setStringList(_key, flags.toList());
    }
  }

  // These choices are local to this conversation. Duplicate sessions and
  // new chats never inherit a temporary model or its lookup trail.
  String? agentChoice(String kind) {
    final prefix = '@agent.$kind.';
    return _flags
        .where((v) => v.startsWith(prefix))
        .firstOrNull
        ?.substring(prefix.length);
  }

  Future<void> setAgentChoice(String kind, String? choice) async {
    if (id == null || id!.isEmpty) throw StateError('Missing conversation id');
    final prefix = '@agent.$kind.';
    final flags = _flags..removeWhere((v) => v.startsWith(prefix));
    if (choice != null) flags.add('$prefix$choice');
    SearchAgent.delegates.forget(id!, network: kind == 'web');
    if (flags.isEmpty) {
      await Prefs().prefs.remove(_key);
    } else {
      await Prefs().prefs.setStringList(_key, flags.toList());
    }
  }

  Future<void> setWeb(bool on) {
    if (!on && id != null) SearchAgent.delegates.forget(id!, network: true);
    return _flag(_webFlag, on && TavilySettings.load().available);
  }

  Future<void> setAllOff(bool off) {
    if (off && id != null) SearchAgent.delegates.forget(id!);
    return _flag('-all', off);
  }

  Future<void> setEnabled(String tool, bool on) {
    if (!Prefs().enabledAiToolIds.contains(tool)) {
      throw ArgumentError.value(tool);
    }
    if (!on && tool == 'book_content_search' && id != null) {
      SearchAgent.delegates.forget(id!, network: false);
    }
    return _flag(tool, !on);
  }

  bool get followsGlobal => _flags.every(_isWeb);

  Future<void> followGlobal() async {
    if (id != null) SearchAgent.delegates.forget(id!);
    if (_flags.contains(_webFlag)) {
      await Prefs().prefs.setStringList(_key, [_webFlag]);
    } else {
      await Prefs().prefs.remove(_key);
    }
  }

  Future<void> clear() async {
    if (id != null) {
      SearchAgent.delegates.forget(id!);
      final store = Prefs().prefs;
      await store.remove(_key);
      for (final key in store
          .getKeys()
          .where((k) => k.startsWith(proposalPrefix))
          .toList()) {
        final receipt = store.get(key);
        if (receipt is List && receipt.firstOrNull == id)
          await store.remove(key);
      }
    }
  }

  static Future<void> clearAll() async {
    SearchAgent.delegates.dispose();
    final store = Prefs().prefs;
    for (final key
        in store.getKeys().where((k) => k.startsWith(prefix)).toList()) {
      await store.remove(key);
    }
  }
}
