import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Request tokens change as soon as the catalog changes. Device grants and
/// reading preferences outlive that request, but only for the same destination.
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

    const destinations = [
      'followUpRoute',
      'searchAgent.book',
      'searchAgent.web'
    ];
    for (final name in destinations) {
      final key = 'localChatScene.$name';
      final route = read(key);
      if (route != null && !same(route, route)) changes[key] = null;
    }
    if (prefs.get('${old}autoChatTitles') == true &&
        !same(_scene(before, 'title'), _scene(after, 'title'))) {
      changes['autoChatTitles'] = null;
    }
    const memory = 'localReadingMemory.personal.background.config';
    final memoryOptions = read(memory);
    if (memoryOptions != null &&
        memoryOptions['enabled'] == true &&
        !same(memoryOptions, memoryOptions)) {
      changes[memory] = jsonEncode({...memoryOptions, 'enabled': false});
    }
    const budget = 'localChatBudget.compaction';
    final compression = read(budget);
    if (compression != null && compression['enabled'] == true) {
      final route = compression['route'];
      final keep = route == null
          ? same(_scene(before, 'chat'), _scene(after, 'chat'))
          : route is Map && same(route, route);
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
