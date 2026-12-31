import 'dart:convert';

import '../db/cloud_database.dart';

/// Bind the requested search tools to the cloud choices for this turn. A
/// different browser can revoke permission while the model is deciding.
/// Only inspect relevant grants, so editing an unrelated setting is harmless.
class SearchPermissions {
  SearchPermissions(
    this.db, {
    required this.session,
    required this.webVisit,
    required bool books,
    required bool notes,
    required this.webEndpoint,
    Iterable<String> additionalTools = const [],
  }) : _ids = [
          if (books) 'search_book',
          if (notes) 'search_notes',
          if (webEndpoint != null) 'search_web',
          ...additionalTools,
        ];

  final CloudDatabase db;
  final String? session;
  final bool webVisit;
  final String? webEndpoint;
  final List<String> _ids;
  String? _initial;
  int? _revision;
  bool _revoked = false;

  Map _read(String key) {
    final rows = db.db
        .select('SELECT state_value FROM web_state WHERE state_key=?', [key]);
    if (rows.isEmpty) return const {};
    final data = jsonDecode(rows.single['state_value'] as String);
    if (data is! Map) throw const FormatException();
    return data;
  }

  // A proposal can outlive the stream or the browser that requested it.
  // Compare only its own grant and the two master switches in the same
  // transaction as the write. A revoke/re-enable cycle changes the stamp.
  String? proposalGrant(String id) {
    final defaults = _read('tool-defaults-v1');
    final local = _read('chat-tools-v1.$session');
    final values = <Object?>[];
    for (final config in [defaults, local]) {
      if (config['allOff'] == true ||
          config[id] == false ||
          config['allOff'] is! bool? ||
          config[id] is! bool?) return null;
      final changes = config['changes'];
      if (changes != null && changes is! Map) return null;
      for (final key in ['allOff', id]) {
        if (changes?[key] is! String?) return null;
        values.add([config[key], changes?[key]]);
      }
    }
    // A native client may use a per-request grant without Web settings.
    if (webVisit && defaults[id] != true && local[id] != true) return null;
    return jsonEncode(values);
  }

  bool current() {
    if (_ids.isEmpty) return true;
    if (_revoked) return false;
    final revision = db.webRevision;
    if (_revision == revision) return true;
    _revoked = true;
    try {
      final defaults = _read('tool-defaults-v1');
      final local =
          session == null ? const {} : _read('chat-tools-v1.$session');
      if (defaults['allOff'] == true || local['allOff'] == true) return false;
      final endpoint = local['webSearch'];
      if (webEndpoint != null &&
          endpoint is String &&
          endpoint.isNotEmpty &&
          endpoint != webEndpoint) return false;
      for (final id in _ids) {
        if (defaults[id] == false || local[id] == false) return false;
        // A thought grants permission for this invocation only. Older
        // conversations saved a pinned URL without a separate toggle.
        if (webVisit &&
            const {'search_web', 'search_book', 'search_notes'}.contains(id) &&
            session != null &&
            local[id] != true &&
            defaults[id] != true &&
            !(id == 'search_web' &&
                webEndpoint != null &&
                endpoint == webEndpoint &&
                webEndpoint!.isNotEmpty)) return false;
      }
      final stamp = jsonEncode([
        for (final choice in [defaults, local])
          for (final key in ['allOff', ..._ids])
            [choice[key], if (choice['changes'] is Map) choice['changes'][key]],
      ]);
      _initial ??= stamp;
      if (_initial != stamp) return false;
      _revision = revision;
      _revoked = false;
      return true;
    } on FormatException {
      return false;
    }
  }
}
