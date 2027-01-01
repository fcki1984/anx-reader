part of 'ai_routes.dart';

/// The old page asks explicitly after receiving done. New pages pin their
/// choices on the submission and only read the resulting receipt thereafter.
extension _ReplyAssistance on AiAndServicesRoutes {
  Future<String> _askAssistance(
      Document options, TurnAssistance pair, bool title,
      {bool Function()? allowed, bool fullTurn = false}) async {
    if (!fullTurn) pair = pair.legacy(title);
    Document? resolve() {
      if (title) return configStore.forScene('title');
      final followUp = options['followUp'] as String;
      if (options['followUpDefault'] == true) {
        return configStore.forTask('followUp', expected: followUp);
      }
      final model = configStore.modelChoice(followUp);
      final effort = options['followUpEffort'] ?? 'auto';
      if (model == null || !CloudServicesConfigStore.efforts.contains(effort)) {
        return null;
      }
      return {...model, 'effort': effort};
    }

    final provider = resolve();
    if (provider == null ||
        (provider['baseUrl'] ?? '').toString().trim().isEmpty ||
        options[title ? 'titleTarget' : 'followUpTarget'] !=
            jsonEncode([provider['baseUrl'], provider['protocol']]) ||
        title &&
            options['expectedTitleModel'] !=
                jsonEncode([provider['id'], provider['model']]) ||
        !title &&
            allowed != null &&
            (options['followUpEffort'] ?? 'auto') !=
                (provider['effort'] ?? 'auto')) {
      throw const ServicesChanged();
    }
    final result = await _completeOnce(
      provider: provider,
      systemPrompt:
          title ? TurnAssistance.titlePrompt : TurnAssistance.suggestionsPrompt,
      timeout: const Duration(seconds: 30),
      allowed: allowed,
      excerpt: pair.excerpt,
      messages: [
        {'role': 'user', 'content': pair.input}
      ],
    );
    if (jsonEncode(resolve()) != jsonEncode(provider) ||
        !(allowed?.call() ?? true)) {
      throw const ServicesChanged();
    }
    return result;
  }

  /// Only a title-only revision is safe to cross. A manual rename, a new
  /// question, a branch change or another edit must still fail closed.
  bool _onlyAutomaticTitle(String sessionId, int before, int after) =>
      db.db.select(r'''
        SELECT 1 FROM ai_turns WHERE session_id=? AND status='done'
          AND json_extract(snapshot, '$._titleFrom')=?
          AND json_extract(snapshot, '$._titleTo')=? LIMIT 1
      ''', [sessionId, before, after]).isNotEmpty;

  Document? _savedAssistance(String id, String messageId) {
    final row = db.db.select(r'''
      SELECT json_extract(snapshot, '$.assistance') AS result
      FROM ai_turns WHERE session_id=? AND status='done'
        AND json_extract(snapshot,'$.messageId')=? LIMIT 1
    ''', [id, messageId]).firstOrNull;
    return row?['result'] == null ? null : jsonDecode(row!['result']);
  }
}

bool _pendingChatChange(Document stored, String id) =>
    (stored['_webMeta'] as List? ?? const []).whereType<Map>().any((m) =>
        (m['proposals'] as List? ?? const []).whereType<Map>().any((p) =>
            p['tool'] == 'manage_chats' &&
            p['state'] == 'pending' &&
            (p['args']?['id']?.toString().trim() ?? id) == id));

/// Lives only from the accepted send until its own optional requests settle.
/// No provider, prompt, source material or settings are added to the receipt.
class _AutomaticAssistance {
  _AutomaticAssistance(this.owner, AiTurn turn, this.options, this.authorized,
      this.deviceName, bool inline)
      : sessionId = turn.sessionId!,
        submissionId = turn.submissionId,
        deviceId = turn.deviceId {
    this.inline = inline && _permitted('inline');
    followUp =
        !inline && options['followUp'] is String && _permitted('followUp');
    title = options['expectedTitleModel'] is String && _permitted('title');
    fullTitle = title && _permitted('title', full: true);
    fullFollowUp = followUp && _permitted('followUp', full: true);
  }

  final AiAndServicesRoutes owner;
  final String sessionId, submissionId, deviceId;
  final Document options;
  final bool Function() authorized;
  final String deviceName;
  late final bool inline, followUp, title, fullTitle, fullFollowUp;
  final Document result = {};

  bool _titlePermitted(Map settings) {
    final original = options['originalTitleModel'];
    final expected = options['expectedTitleModel'];
    final target = options['titleTarget'];
    if (settings['titleTarget'] != target) return false;
    if (original == null) return settings['title'] == expected;

    // Only a new submission pinned by the current page can carry forward
    // an old opt-in. Never redirect a request already pinned to an old id.
    if (original is! String || settings['title'] != original) return false;
    final prior = jsonDecode(original);
    final scene = owner.configStore.forScene('title');
    if (scene == null ||
        prior is! List ||
        prior.length != 2 ||
        prior.first is! String ||
        prior.first.trim().isEmpty ||
        prior.first == scene['id'] ||
        prior.last != scene['model'] ||
        expected != jsonEncode([scene['id'], scene['model']]) ||
        target != jsonEncode([scene['baseUrl'], scene['protocol']])) {
      return false;
    }
    // Count disabled accounts as well. A second account at the same
    // destination is ambiguous even if one of its keys is temporarily off.
    final model = scene['model'] as String;
    final providers =
        owner.configStore.loadRawConfig()['ai']['providers'] as List;
    final matches = providers.whereType<Document>().where((p) =>
        p['baseUrl'] == scene['baseUrl'] &&
        (p['model'] == model ||
            (p['models'] as List? ?? const []).contains(model)) &&
        CloudServicesConfigStore.forModel(p, model)['protocol'] ==
            scene['protocol']);
    return matches.length == 1 && matches.single['id'] == scene['id'];
  }

  bool _permitted(String kind, {bool full = false}) {
    try {
      if (!authorized()) return false;
      final rows = owner.db.db.select('''
        SELECT state_key,state_value FROM web_state
        WHERE state_key IN ('turn-assistance-v1','ai-scene-off-v1.chat','ai-scene-off-v1.title')
      ''');
      final state = {
        for (final row in rows) row['state_key']: row['state_value']
      };
      if (state.containsKey('ai-scene-off-v1.chat') ||
          !state.containsKey('turn-assistance-v1')) return false;
      final settings = jsonDecode(state['turn-assistance-v1']);
      if (settings is! Map) return false;
      // The submitted page and the current cloud grant must agree. Old
      // clients can replace this whole object while an answer is running.
      final field = '${kind}FullTurn';
      if (full && (settings[field] != true || options[field] != true)) {
        return false;
      }
      if (kind == 'title') {
        return !state.containsKey('ai-scene-off-v1.title') &&
            _titlePermitted(settings);
      }
      final choice = settings['followUp'];
      if (kind == 'inline') return choice == 'inline';
      if (choice is! String || choice.isEmpty || choice == 'inline')
        return false;
      if (options['followUpDefault'] == true) {
        // Legacy individual choices also follow a later configured default.
        // forTask verifies the submitted id, destination and effort.
        if (choice == 'default') return true;
        final legacy = jsonDecode(choice);
        return legacy is List &&
            legacy.length == 2 &&
            legacy.every((v) => v is String && v.isNotEmpty);
      }
      final defaults = owner.configStore.loadRawConfig()['ai']['taskDefaults'];
      return (defaults is! Map || !defaults.containsKey('followUp')) &&
          choice != 'default' &&
          choice == options['followUp'] &&
          settings['followUpTarget'] == options['followUpTarget'] &&
          (settings['followUpEffort'] ?? 'auto') ==
              (options['followUpEffort'] ?? 'auto');
    } on Object {
      // A damaged or unrecognised option cannot authorize a model request.
      return false;
    }
  }

  void keepInline(List<String> items) {
    if (!inline || !_permitted('inline')) return;
    if (items.isEmpty) {
      result['unavailable'] = ['followUp'];
      result['reasons'] = {'followUp': 'inline_missing'};
    } else {
      result['suggestions'] = items;
    }
  }

  bool _current(String kind) =>
      _permitted(kind) &&
      owner.db.db.select(
          "SELECT 1 FROM ai_turns WHERE submission_id=? AND session_id=? AND status='done'",
          [submissionId, sessionId]).isNotEmpty;

  // Serialize changes to the optional fields only. Reading a turn and
  // receiving its suggestions must commute, even from different devices.
  void _save({int? before, int? after}) {
    owner.db.db.execute('''
      UPDATE ai_turns SET snapshot=json_patch(snapshot, ?)
      WHERE submission_id=? AND session_id=? AND status='done'
    ''', [
      jsonEncode({
        'assistance': result,
        if (before != null) '_titleFrom': before,
        if (after != null) '_titleTo': after,
      }),
      submissionId,
      sessionId,
    ]);
    if (owner.db.db.updatedRows != 1) throw const ConversationConflict();
  }

  Future<void> _record(String kind,
      {List<String>? suggestions, Object? error}) async {
    final changed = await owner.db.writeTxn(() {
      if (!_current(kind)) return false;
      if (suggestions != null) {
        result['suggestions'] = suggestions;
      } else {
        (result['unavailable'] ??= <String>[]).add(kind);
        if (error != null) {
          (result['reasons'] ??= <String, String>{})[kind] =
              TurnAssistance.failureCode(error);
        }
      }
      _save();
      return true;
    });
    if (changed) owner.eventBus.publishTurns(readOnly: true);
  }

  static bool _canName(Document stored, String id) =>
      stored['customTitle'] == null &&
      stored['fieldUpdates']?['customTitle'] == null &&
      stored['fieldUpdates']?['generatedTitle'] == null &&
      !_pendingChatChange(stored, id);

  Future<void> _applyTitle(String raw, Object? initialTitle) async {
    // A follow-up may already be generating. Its transcript revision is
    // pinned. Wait for it without blocking the next question or its stream.
    while (_current('title')) {
      final active = owner._activeTurns.values
          .where((t) => t.sessionId == sessionId && !t.settled)
          .firstOrNull;
      if (active == null) break;
      await active.drained.future;
    }
    int? webRevision;
    final seq = await owner.db.writeTxn(() {
      if (!_current('title') || owner.isReplying(sessionId)) return null;
      final row = owner.db.db.select(
          'SELECT server_seq,payload_json FROM ai_sessions WHERE session_id=? AND is_deleted=0',
          [sessionId]).firstOrNull;
      if (row == null) return null;
      final native = ConversationCodec.native(jsonDecode(row['payload_json']));
      if (!_canName(native, sessionId) ||
          native['generatedTitle'] != initialTitle) return null;
      TurnAssistance.applyTitle(native, raw);
      final revision = owner._writeSession(sessionId, native, deviceId);
      _save(before: row['server_seq'], after: revision);
      webRevision = owner._advanceTitleReportInTxn(
          sessionId, native, row['server_seq'], revision);
      return revision;
    });
    if (seq == null) return;
    if (webRevision != null) owner.eventBus.publishWebState(webRevision!, null);
    owner.eventBus.publish(CloudSyncEvent(
        seq: seq,
        sourceDevice: deviceId,
        sourceName: deviceName,
        changes: [
          {'type': 'ai.updated', 'sessionId': sessionId}
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch));
    owner.eventBus.publishTurns();
  }

  Future<void> after(int revision, String messageId) async {
    if (!title && !followUp) return;
    final stored = owner._stored(sessionId, revision);
    final session = ConversationCodec.web(stored, revision);
    final initialTitle = stored['generatedTitle'];
    Future<void> generate(String kind, TurnAssistance? pair) async {
      final naming = kind == 'title';
      try {
        if (pair == null || !_current(kind)) return;
        final full =
            (naming ? fullTitle : fullFollowUp) && _permitted(kind, full: true);
        final response = await owner._askAssistance(options, pair, naming,
            fullTurn: full,
            allowed: () =>
                _current(kind) && (!full || _permitted(kind, full: true)));
        if (naming) {
          await _applyTitle(response, initialTitle);
        } else {
          await _record(kind,
              suggestions: TurnAssistance.suggestions(response));
        }
      } catch (error) {
        await _record(kind, error: error);
      }
    }

    await Future.wait([
      if (title && _canName(stored, sessionId))
        generate(
            'title',
            TurnAssistance.fromSession(session, messageId,
                title: true, firstSuccess: true)),
      if (followUp)
        generate('followUp',
            TurnAssistance.fromSession(session, messageId, title: false)),
    ]);
  }
}
