part of 'ai_routes.dart';

/// Background work shares the cloud library's lifetime, not the event stream.
extension _CloudMaintenance on AiAndServicesRoutes {
  void _background(Future<void> Function() work) {
    late final Future<void> pending;
    final watch = Stopwatch()..start();
    pending = Future<void>.sync(work).catchError((Object error) {
      // Maintenance cannot retract an answer that has already been saved.
      if (!_closing &&
          error is! ConversationConflict &&
          error is! ServicesChanged) {
        logs?.record(LogCategory.model, operation: LogOperation.maintenance,
            durationMs: watch.elapsedMilliseconds, code: 'failed');
      }
    }).whenComplete(() => _maintenance.remove(pending));
    _maintenance.add(pending);
  }

  Future<String> _summarizeBatch(Document provider, CompactPlan plan,
      String batch, Completer<void> stop, bool Function() current) async {
    final timer = Stopwatch()..start();
    String? code;
    try {
      return await _completeOnce(
          allowed: current,
          usage: plan.summaryUsage,
          provider: plan.route == 'default'
              ? provider
              : {...provider, 'effort': plan.effort},
          abort: stop.future,
          timeout: Duration(seconds: plan.timeout),
          systemPrompt: plan.prompt,
          messages: [
            {'role': 'user', 'content': batch}
          ],
          maxTokens: plan.requestedOutput > 0 ? plan.requestedOutput : null);
    } catch (e) {
      code = AiFailure.upstream('model', e).code;
      rethrow;
    } finally {
      logs?.record(LogCategory.model, operation: LogOperation.compact,
          durationMs: timer.elapsedMilliseconds,
          code: code,
          cancelled: stop.isCompleted);
    }
  }

  /// Build while holding the same transaction that advances the web cursor.
  /// A completed job can be observed from another browser immediately.
  Future<void> _writeManagedState(Map<String, String> Function() build) async {
    final revision = await db.writeTxn(() => _storeManagedInTxn(build()));
    if (revision != null) eventBus.publishWebState(revision, null);
  }

  int? _storeManagedInTxn(Map<String, String> writes) {
    if (writes.isEmpty) return null;
    final next = db.webRevision + 1;
    db.setMeta('web_revision', '$next');
    const prefix = 'autoCompact-result-v1.';
    for (final entry in writes.entries) {
      final session = entry.key.startsWith(prefix)
          ? entry.key.substring(prefix.length)
          : null;
      db.db.execute('''
        INSERT OR REPLACE INTO web_state
          (state_key,state_value,revision,session_id) VALUES (?,?,?,?)
      ''', [entry.key, entry.value, next, session]);
    }
    return next;
  }

  // The next sender can be a different browser that has not received the
  // latest web-state event yet. Recheck the report inside the same write
  // transaction that appends the question. append() still verifies every
  // immutable message, parent and revision before committing the new row.
  void _adoptPreparedSummary(
      String id, Document old, int revision, Document payload) {
    if (payload['editMessageId'] != null) return;
    final row = db.db.select('''
      SELECT result.state_value AS report, policy.state_value AS policy,
        COALESCE((SELECT state_value FROM web_state WHERE state_key=?),'') AS stamp
      FROM web_state result
      JOIN web_state policy ON policy.state_key='autoCompact-v1'
      WHERE result.state_key=? AND result.session_id=?
        AND NOT EXISTS (SELECT 1 FROM web_state WHERE state_key='ai-scene-off-v1.chat')
    ''', [
      'autoCompact-session-v1.$id',
      'autoCompact-result-v1.$id',
      id
    ]).firstOrNull;
    if (row == null) return;
    try {
      final result = jsonDecode(row['report'] as String);
      final settings = jsonDecode(row['policy'] as String);
      final stamp = row['stamp'] as String;
      if (result is! Document ||
          settings is! Document ||
          result['managed'] != true) return;
      final checkpoint = result['checkpoint'];
      if (checkpoint is! Map ||
          checkpoint['throughId'] is! String ||
          checkpoint['text'] is! String ||
          (checkpoint['text'] as String).trim().isEmpty) return;
      if (result['revision'] != revision ||
          settings['enabled'] != true ||
          stamp.startsWith('paused.') ||
          result['sessionStamp'] != stamp ||
          result['policyStamp'] != (settings['stamp'] ?? '')) return;
      final session = ConversationCodec.web(old, revision);
      final tip =
          payload['continueFrom'] ?? (session['messages'] as List).length - 1;
      if (tip is! int || tip < 0 || tip >= session['messages'].length) return;
      final path = ConversationCodec.branch(session, tip: tip);
      if (path.isEmpty ||
          path.last['id'] != result['messageId'] ||
          path.last['role'] != 'assistant' ||
          path.last['interruption'] != null) return;
      final current = ConversationCodec.summaryForPath(session, path);
      final index = path.indexWhere((m) =>
          m['id'] == checkpoint['throughId'] &&
          m['role'] == 'assistant' &&
          m['interruption'] == null &&
          (m['content'] as String).trim().isNotEmpty);
      if (index < 0 ||
          current != null &&
              path.indexWhere((m) => m['id'] == current['throughId']) >= index)
        return;
      payload['contextSummary'] = {
        'throughId': checkpoint['throughId'],
        'text': checkpoint['text']
      };
    } on FormatException {
      // Optional state from an outdated or corrupt peer never blocks chat.
    }
  }

  // A managed report may already be visible when the title arrives. Move
  // only a matching report from the exact pre-title version in the same
  // transaction. Policy and session stamps stay intact, including revocation.
  int? _advanceTitleReportInTxn(
      String id, Document native, int before, int after) {
    final key = 'autoCompact-result-v1.$id';
    final stored = db.db.select(
        'SELECT state_value FROM web_state WHERE state_key=? AND session_id=?',
        [key, id]).firstOrNull;
    if (stored == null) return null;
    try {
      final report = jsonDecode(stored['state_value']);
      final meta = native['_webMeta'];
      if (report is! Document ||
          report['managed'] != true ||
          report['revision'] != before ||
          report['messageId'] is! String ||
          meta is! List) return null;
      final tip = native['activeTip'] ?? meta.length - 1;
      if (tip is! int ||
          tip < 0 ||
          tip >= meta.length ||
          meta[tip] is! Map ||
          meta[tip]['id'] != report['messageId']) return null;
      report['revision'] = after;
      return _storeManagedInTxn({key: jsonEncode(report)});
    } on FormatException {
      return null;
    }
  }
}

class _CompressionBusy implements Exception {
  const _CompressionBusy();
}

/// A policy belongs to one question. Replacing a model, disabling chat, pausing
/// the session or clearing its summary invalidates an already scheduled job.
class _AutomaticSummary {
  _AutomaticSummary(
      this.owner,
      this.sessionId,
      this.deviceId,
      this.conversation,
      this.authorized,
      this.policyRevision,
      this.sessionStamp,
      this.plan,
      this.provider);

  final AiAndServicesRoutes owner;
  final String sessionId, deviceId, sessionStamp;
  final int policyRevision;
  final Document conversation;
  final bool Function() authorized;
  final CompactPlan plan;
  final Document? provider;
  final Document report = {};
  int get limit => conversation['contextLimit'] as int? ?? 256000;
  int get outputReserve => modelOutputReserve(conversation);
  int _overhead = 0;
  final _decisions = <Document>[];
  String? _cacheScope;
  String _prefix = '';

  // Persist the preflight with the actual answer, even when the background
  // report for this session has since advanced to a different branch.
  Document? get receipt => !plan.automatic || !_policyCurrent()
      ? null
      : {
          if (_cacheScope != null) 'cacheScope': _cacheScope,
          if (_decisions.isNotEmpty) 'decisions': List.of(_decisions),
          for (final field in ['handoff', 'toolCompaction'])
            if (report[field] != null) field: report[field],
        };

  String _scope(Document? summary) => sha256
      .convert(utf8.encode(jsonEncode([
        sessionId,
        conversation['id'],
        CloudServicesConfigStore.endpointTag(conversation),
        conversation['protocol'],
        conversation['model'],
        _prefix,
        summary?['throughId'],
        summary?['text'],
      ])))
      .toString();

  Document _decision(String stage) {
    final entry = <String, dynamic>{
      'stage': stage,
      'windowTokens': limit,
      'reservedTokens': outputReserve,
    };
    _decisions.add(entry);
    return entry;
  }

  String get key => 'autoCompact-result-v1.$sessionId';

  static _AutomaticSummary? read(AiAndServicesRoutes owner, String sessionId,
      String deviceId, Document conversation, bool Function() authorized) {
    final sql = owner.db.db;
    final row = sql
        .select(
            "SELECT revision,state_value FROM web_state WHERE state_key='autoCompact-v1'")
        .firstOrNull;
    if (row == null) return null;
    try {
      final settings = jsonDecode(row['state_value'] as String);
      if (settings is! Document) return null;
      final stamp = sql.select(
              'SELECT state_value FROM web_state WHERE state_key=?', [
            'autoCompact-session-v1.$sessionId'
          ]).firstOrNull?['state_value'] as String? ??
          '';
      final enabled =
          settings['enabled'] == true && !stamp.startsWith('paused.');
      // Recalling earlier pairs from an existing summary is independent of
      // permission to create new summaries. Keep its receipt across browsers.
      if ((!enabled && settings['recall'] != true) ||
          sql
              .select(
                  "SELECT 1 FROM web_state WHERE state_key='ai-scene-off-v1.chat'")
              .isNotEmpty) return null;
      final config = owner.configStore;
      final defaults = config.loadRawConfig()['ai']['taskDefaults'];
      if (settings['useConversation'] == true) {
        settings['route'] = '';
      } else if (defaults is Map && defaults.containsKey('compression')) {
        settings.addAll({'route': 'default', 'target': '', 'effort': 'auto'});
      }
      final plan = CompactPlan(settings, automatic: enabled);
      final provider = !enabled
          ? null
          : plan.route == 'default'
              ? config.forTask('compression')
              : plan.route.isEmpty
                  ? conversation
                  : config.modelChoice(plan.route);
      final expected = plan.values['target'];
      final available = provider != null &&
          (provider['baseUrl'] ?? '').toString().trim().isNotEmpty &&
          (plan.route.isEmpty ||
              expected == null ||
              expected == '' ||
              expected ==
                  jsonEncode([provider['baseUrl'], provider['protocol']]));
      // An unavailable summary destination never borrows the chat model.
      Document? destination;
      if (available) {
        try {
          plan.forProvider(provider);
          destination = provider;
        } on ModelInputTooLarge {
          // A legacy output limit can exceed a newly selected model window.
          // Keep the foreground answer and its independently enabled policy.
        }
      }
      return _AutomaticSummary(owner, sessionId, deviceId, conversation,
          authorized, row['revision'] as int, stamp, plan, destination);
    } on Object {
      // Invalid optional settings never authorize a model request.
      return null;
    }
  }

  // An independent summarizer must still match its original destination.
  // In-turn work uses streamModel's foreground authorization and provider
  // checks. Only check the selected compression policy and session here,
  // so an unrelated memory-model change cannot turn off the chat tool loop.
  bool current([int? revision]) =>
      owner.configStore.revision == conversation['_revision'] &&
      _policyCurrent(revision);

  bool _policyCurrent([int? revision]) {
    if (!authorized() || !owner.configStore.providerCurrent(conversation)) {
      return false;
    }
    final sql = owner.db.db;
    return sql.select('''
      SELECT 1 FROM web_state
      WHERE state_key='autoCompact-v1' AND revision=?
        AND NOT EXISTS (SELECT 1 FROM web_state WHERE state_key='ai-scene-off-v1.chat')
        AND COALESCE((SELECT state_value FROM web_state WHERE state_key=?),'')=?
        AND (? IS NULL OR EXISTS (SELECT 1 FROM ai_sessions
          WHERE session_id=? AND server_seq=? AND is_deleted=0))
      ''', [
      policyRevision,
      'autoCompact-session-v1.$sessionId',
      sessionStamp,
      revision,
      sessionId,
      revision
    ]).isNotEmpty;
  }

  // Only after-turn summaries may follow the proven title-only write.
  // Question preparation and all other version checks remain strict.
  int? _afterRevision(int saved) {
    final latest = owner.db.db.select(
        'SELECT server_seq FROM ai_sessions WHERE session_id=? AND is_deleted=0',
        [sessionId]).firstOrNull?['server_seq'] as int?;
    if (latest == null ||
        (saved != latest &&
            !owner._onlyAutomaticTitle(sessionId, saved, latest)) ||
        !current(latest)) return null;
    return latest;
  }

  int? toolThreshold() => plan.automatic && _policyCurrent()
      ? (limit * plan.trigger / 100).ceil()
      : null;

  /// In-turn compaction is owned by the active chat transport. No tool
  /// evidence is sent to the separately selected history summarizer.
  ToolCompactionPolicy? toolPolicy(String question) {
    final threshold = toolThreshold();
    if (threshold == null) return null;
    return ToolCompactionPolicy(
        threshold: threshold,
        recent: plan.toolRecent,
        material: plan.material,
        output: plan.requestedOutput > 0 ? plan.requestedOutput : null,
        timeout: Duration(seconds: plan.timeout),
        question: question,
        report: (value) => report['toolCompaction'] = value);
  }

  void applyHandoff(
      Document session, int question, List<Map<String, String>> prompt,
      {required int budget, required int overhead}) {
    if (!plan.automatic || !_policyCurrent(session['revision'])) return;
    _cacheScope = _scope(session['contextSummary']);
    final handoff = applyWorkingHandoff(session, question, prompt,
        ttl: plan.handoffTurns, budget: budget, overhead: overhead);
    if (handoff != null) report['handoff'] = handoff;
  }

  /// Process the history behind this question, never the question itself,
  /// its image, temporary references or the material from an unselected branch.
  Future<Document?> before(Document session, int question, int pending,
      int memoryTokens, Completer<void> chatStop,
      {int overhead = 0, String prefix = ''}) async {
    if (!plan.automatic || chatStop.isCompleted) return null;
    _overhead = overhead;
    _prefix = sha256.convert(utf8.encode(prefix)).toString();
    final decision = _decision('before');
    final path = ConversationCodec.branch(session, tip: question);
    Document? prior;
    var adjacent = true;
    for (final message in path.reversed.skip(1)) {
      if (message['role'] == 'assistant' &&
          message['interruption'] == null &&
          (message['content'] as String).trim().isNotEmpty) {
        prior = message;
        break;
      }
      adjacent = false;
      // Keep interrupted and not-yet-answered turns verbatim until there
      // is a later, complete answer to anchor a checkpoint.
      pending += estimateChatTokens(message['content'] as String) + 8;
    }
    if (prior == null) {
      decision.addAll({'action': 'skipped', 'reason': 'no_history'});
      return null;
    }
    final priorId = prior['id'];
    final tip =
        (session['messages'] as List).indexWhere((m) => m['id'] == priorId);
    if (tip < 0 || session['contextSummary']?['throughId'] == priorId) {
      decision.addAll({'action': 'skipped', 'reason': 'unchanged'});
      return null;
    }
    final last = prior['timestampMs'];
    final age = last is int && last > 0
        ? DateTime.now().millisecondsSinceEpoch - last
        : null;
    final minutes = age != null && age >= 0 ? age ~/ 60000 : null;
    if (minutes != null) decision['idleMinutes'] = minutes;
    final idle =
        plan.coldAfter > 0 && minutes != null && minutes >= plan.coldAfter;
    final cold = idle && plan.coldTrigger < plan.trigger;
    // The last tool continuation can hit a tool-only prefix which is gone
    // on the next ordinary turn. Only compare first-request counters from
    // this same saved answer and destination, never cumulative cache usage.
    final usage = prior['usage'];
    final cached = usage is Map ? usage['firstCacheReadTokens'] : null;
    final input = usage is Map ? usage['firstInputTokens'] : null;
    final sample = usage is Map ? usage['compaction'] : null;
    final sameScope = sample is Map &&
        sample['cacheScope'] == _scope(session['contextSummary']);
    final comparable = adjacent &&
        sameScope &&
        cached is int &&
        cached >= 0 &&
        input is int &&
        input > 0 &&
        cached <= input;
    if (comparable) decision['cacheReadTokens'] = cached;
    final warm = comparable &&
        cached > 0 &&
        !idle &&
        (plan.coldAfter == 0 || minutes != null);
    final reason = cold ? 'cold' : 'before';
    final checkpoint = await _summarize(
        session, tip, memoryTokens, reason, decision,
        pending: pending,
        chatStop: chatStop,
        deferWarm: warm,
        reuseUsage: sameScope);
    if (checkpoint != null) report['applied'] = reason;
    return checkpoint;
  }

  Future<Document?> _summarize(Document session, int tip, int memoryTokens,
      String reason, Document decision,
      {int pending = 0,
      Completer<void>? chatStop,
      bool deferWarm = false,
      bool reuseUsage = true}) async {
    final revision = session['revision'] as int;
    final model = provider;
    bool sameBranch() => reason == 'after'
        ? _afterRevision(revision) != null
        : current(revision);
    if (!sameBranch()) return null;
    if (model == null) {
      decision.addAll({'action': 'skipped', 'reason': 'unavailable'});
      return null;
    }
    // The question has already advanced the session revision. Stop an
    // obsolete outlet request immediately. Only wait for this cancellation
    // to drain if sending the new turn as-is would exceed the hard window.
    final previous = reason == 'after'
        ? null
        : owner._compressions.cancelOlder(sessionId, revision);
    Completer<void>? stop;
    bool valid() =>
        stop?.isCompleted != true &&
        chatStop?.isCompleted != true &&
        sameBranch();
    void cancel() {
      if (stop?.isCompleted == false) stop!.complete();
    }

    Timer? timer;
    void Function()? unregister;
    try {
      final result = await compactBranch(session, tip, (material) async {
        if (stop == null) {
          if (previous != null && decision['reason'] == 'window') {
            await Future.any([previous, if (chatStop != null) chatStop.future]);
          }
          if (!valid()) throw const ConversationConflict();
          stop = owner._compressions.start(
              sessionId, deviceId, const Uuid().v4(), plan,
              revision: revision);
          if (stop == null) throw const _CompressionBusy();
          owner._summaryStops[sessionId] = stop!;
          timer = Timer.periodic(const Duration(seconds: 1), (_) {
            if (!valid()) cancel();
          });
          unregister = owner.auth.onCredentialsChanged(() {
            if (!valid()) cancel();
          });
          if (chatStop != null)
            unawaited(chatStop.future.then((_) => cancel()));
        }
        if (!valid()) throw const ConversationConflict();
        return owner._summarizeBatch(model, plan, material, stop!, valid);
      },
          settings: plan,
          cold: reason == 'cold',
          adaptive: true,
          decision: decision,
          deferWarm: deferWarm,
          reuseUsage: reuseUsage,
          overhead: _overhead,
          pending: pending,
          limit: limit,
          outputReserve: outputReserve,
          memoryTokens: memoryTokens);
      if (!valid() || result['skipped'] == true) return null;
      report['reason'] = reason;
      if (result['partial'] == true) report['partial'] = true;
      return {'throughId': result['throughId'], 'text': result['summary']};
    } on _CompressionBusy {
      decision.addAll({'action': 'skipped', 'reason': 'busy', 'requests': 0});
      return null;
    } catch (error) {
      if (valid()) {
        report.addAll({'failed': true, 'reason': reason});
        decision.addAll({
          'action': 'failed',
          'reason': error is AiFailure && error.code == 'model_length'
              ? 'model_length'
              : 'failed'
        });
      }
      return null;
    } finally {
      timer?.cancel();
      unregister?.call();
      if (stop != null) {
        owner._summaryStops.remove(sessionId);
        owner._compressions.finish(sessionId);
      }
    }
  }

  // The pending checkpoint and recalled excerpts may expire or be discarded.
  // Only keep this turn's decision and model-reported usage with the answer.
  // Mutate one snapshot field so read acknowledgements, retry information
  // and a concurrent title or follow-up update remain independent.
  bool _keepDecision(String? submissionId, int revision, String messageId) {
    final decision =
        _decisions.where((d) => d['stage'] == 'after').singleOrNull;
    if (submissionId == null || decision == null) return false;
    final safe = {
      for (final field in const [
        'stage',
        'action',
        'reason',
        'throughId',
        'windowTokens',
        'reservedTokens',
        'beforeTokens',
        'afterTokens',
        'targetTokens',
        'triggerTokens',
        'inputTokens',
        'cacheReadTokens',
        'requests',
        'usage',
      ])
        if (decision.containsKey(field)) field: decision[field],
    };
    owner.db.db.execute(r'''
      UPDATE ai_turns SET snapshot=json_set(snapshot, '$.compaction', json(?))
      WHERE submission_id=? AND session_id=? AND status='done'
        AND json_extract(snapshot, '$.messageId')=?
        AND json_extract(snapshot, '$.revision')=?
        AND json_type(snapshot, '$.compaction') IS NULL
    ''', [
      jsonEncode({
        'decisions': [safe]
      }),
      submissionId,
      sessionId,
      messageId,
      revision,
    ]);
    return owner.db.db.updatedRows == 1;
  }

  Future<void> after(
      int revision, String messageId, List<List<String>> recalled,
      {String? submissionId}) async {
    final latest = _afterRevision(revision);
    if (latest == null) return;
    final stored = owner._stored(sessionId, latest);
    final session = ConversationCodec.web(stored, latest);
    final messages = session['messages'] as List;
    final tip = messages.length - 1;
    if (tip < 0 ||
        messages[tip]['id'] != messageId ||
        messages[tip]['role'] != 'assistant' ||
        messages[tip]['interruption'] != null ||
        session['readOnly'] == true) return;
    if (recalled.isNotEmpty) report['recalled'] = recalled;
    // Do not immediately repeat a failed preflight. It can be retried on a
    // later turn with unchanged originals.
    if (plan.automatic &&
        report['failed'] != true &&
        report['partial'] != true) {
      var memoryTokens = 0;
      final access = MemoryAccess(owner.db, sessionId);
      if (access.allowed(attach: true)) {
        final positions = <String, int>{};
        final history = ConversationCodec.prompt(session,
            tip: tip, questionPositions: positions);
        memoryTokens = ChatMemories(
                access.active(),
                stored['_memoryAnchors'] as Map? ?? const {},
                positions,
                history.length)
            .tokens;
      }
      final checkpoint = await _summarize(
          session, tip, memoryTokens, 'after', _decision('after'));
      if (checkpoint != null) report['checkpoint'] = checkpoint;
    }
    if (_decisions.isNotEmpty) report['decisions'] = _decisions;
    var changed = false;
    await owner._writeManagedState(() {
      final published = _afterRevision(revision);
      if (published == null) return {};
      changed = _keepDecision(submissionId, revision, messageId);
      final prior = owner.db.db
          .select('SELECT 1 FROM web_state WHERE state_key=?', [key]);
      if (report.isEmpty && prior.isEmpty) return {};
      return {
        key: jsonEncode({
          'managed': true,
          'revision': published,
          'messageId': messageId,
          'sessionStamp': sessionStamp,
          'policyStamp': plan.values['stamp'] ?? '',
          ...report,
        })
      };
    });
    if (changed) owner.eventBus.publishTurns(readOnly: true);
  }
}
