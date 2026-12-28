import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Request tokens change as soon as the catalog changes. Explicit device
/// grants can follow a new cloud default. A silently redirected endpoint
/// must still be confirmed before resuming the affected background work.
abstract final class CloudTaskPreferences {
  static String prefix(String scope) =>
      'localChatScene.cloud.${sha256.convert(utf8.encode(scope))}.';

  static (String, String, String, String)? _target(Map? catalog, Map? route) {
    final id = route?['providerId'] ?? route?['id'];
    final model = route?['model'];
    final providers = catalog?['providers'];
    if (id is! String || model is! String || providers is! List) return null;
    for (final p in providers.whereType<Map>()) {
      if (p['id'] != id || p['enabled'] != true) continue;
      if (p['models'] is! List || !(p['models'] as List).contains(model)) {
        return null;
      }
      return (
        id,
        model,
        p['baseUrl'] as String,
        (p['modelProtocols']?[model] ?? p['protocol']) as String
      );
    }
    return null;
  }

  static Map? _scene(Map? catalog, String scene) {
    final route = catalog?['routes']?[scene] ?? catalog?['scenes']?[scene];
    if (route is Map) return route;
    if (catalog == null || catalog['scenes']?.containsKey(scene) == true) {
      return null;
    }
    final id = catalog['activeProviderId'];
    for (final p in (catalog['providers'] as List).whereType<Map>()) {
      if (p['id'] == id) return p;
    }
    return null;
  }

  /// Carry the old 7018 namespace forward on routine edits. When a grant must
  /// be revoked, use a fresh namespace and copy only still-valid choices. A
  /// partial write cannot revive consent for a replaced destination.
  static List<Future<bool>> reconcile({
    required SharedPreferences prefs,
    required String oldScope,
    required String newScope,
    required Map? before,
    required Map? after,
    required Map nextRow,
  }) {
    final old = prefix(oldScope);
    final changes = <String, String?>{};
    bool same(Map? a, Map? b) {
      final oldTarget = _target(before, a);
      return oldTarget != null && oldTarget == _target(after, b);
    }

    Map? read(String key) {
      final value = prefs.get('$old$key');
      if (value is String && value.isNotEmpty) {
        try {
          final route = jsonDecode(value);
          if (route is Map) return route;
        } on FormatException {
          // Invalid local choices must never authorize a request.
        }
      }
      return null;
    }

    bool managed(Map? catalog, String task) {
      final choices = catalog?['taskDefaults'];
      return choices is Map && choices.containsKey(task);
    }

    // Changing the selected model is the point of following a shared
    // default. Replacing the endpoint or protocol of the same model still
    // invalidates a local grant, as does removing or withdrawing the task.
    bool keepTask(String task, Map? local) {
      final previous =
          managed(before, task) ? before!['taskDefaults'][task] : local;
      final next = managed(after, task) ? after!['taskDefaults'][task] : local;
      if (previous is! Map || next is! Map) return false;
      final a = _target(before, previous);
      final b = _target(after, next);
      if (a == null || b == null) return false;
      if (a.$1 != b.$1) return true;
      return a.$3 == b.$3 && (a.$2 != b.$2 || a.$4 == b.$4);
    }

    const destinations = [
      'followUpRoute',
      'searchAgent.book',
      'searchAgent.web'
    ];
    for (final name in destinations) {
      final key = 'localChatScene.$name';
      final route = read(key);
      final task = switch (name) {
        'followUpRoute' => 'followUp',
        'searchAgent.book' => 'bookAgent',
        _ => 'webAgent',
      };
      if (name == 'followUpRoute') {
        if ((route != null || prefs.get('$old$key') == 'default') &&
            !keepTask(task, route)) {
          changes[key] = null;
        }
      } else if (route != null &&
          !managed(after, task) &&
          !same(route, route)) {
        changes[key] = null;
      }
    }
    if (prefs.get('${old}autoChatTitles') == true &&
        !same(_scene(before, 'title'), _scene(after, 'title'))) {
      changes['autoChatTitles'] = null;
    }
    const memory = 'localReadingMemory.personal.background.config';
    final memoryOptions = read(memory);
    if (memoryOptions != null &&
        memoryOptions['enabled'] == true &&
        !keepTask('memory', memoryOptions)) {
      changes[memory] = jsonEncode({...memoryOptions, 'enabled': false});
    }
    const budget = 'localChatBudget.compaction';
    final compression = read(budget);
    if (compression != null && compression['enabled'] == true) {
      final route = compression['route'];
      final keep = compression['useConversation'] == true
          ? same(_scene(before, 'chat'), _scene(after, 'chat'))
          : route == null &&
                  !managed(before, 'compression') &&
                  !managed(after, 'compression')
              ? same(_scene(before, 'chat'), _scene(after, 'chat'))
              : keepTask(
                  'compression', route is Map ? route : _scene(before, 'chat'));
      if (!keep) {
        changes[budget] = jsonEncode({...compression, 'enabled': false});
      }
    }
    if (changes.isEmpty) {
      nextRow['preferenceScope'] = oldScope;
      return const [];
    }
    final fresh = prefix(newScope);
    final writes = <Future<bool>>[];
    for (final name in [
      for (final destination in destinations) 'localChatScene.$destination',
      'autoChatTitles',
      'aiEffort_followUp',
      memory,
      budget,
    ]) {
      final value =
          changes.containsKey(name) ? changes[name] : prefs.get('$old$name');
      if (value is bool) writes.add(prefs.setBool('$fresh$name', value));
      if (value is String) writes.add(prefs.setString('$fresh$name', value));
    }
    return writes;
  }
}
