part of 'ai_routes.dart';

/// The source is the committed pair, not the current tip. An appended question
/// or an automatic title change is harmless while extraction is in flight.
typedef _MemorySource = ({
  String session,
  int revision,
  String questionId,
  String question,
  String answerId,
  String answer,
});

extension _MemoryMaintenance on AiAndServicesRoutes {
  void _verifyMemorySource(_MemorySource source) {
    final row = db.db.select('''
      SELECT server_seq,payload_json FROM ai_sessions
      WHERE session_id=? AND is_deleted=0
    ''', [source.session]).firstOrNull;
    if (row == null) throw const ConversationConflict();
    final revision = row['server_seq'] as int;
    if (revision == source.revision) return;
    final session = ConversationCodec.web(
        jsonDecode(row['payload_json'] as String), revision);
    final messages = session['messages'] as List;
    final q = messages.indexWhere((m) => m['id'] == source.questionId);
    final a = messages.indexWhere((m) => m['id'] == source.answerId);
    if (q < 0 ||
        a <= q ||
        (messages[a]['parent'] ?? a - 1) != q ||
        messages[q]['role'] != 'user' ||
        messages[q]['content'] != source.question ||
        messages[a]['role'] != 'assistant' ||
        messages[a]['content'] != source.answer ||
        messages[a]['interruption'] != null) {
      throw const ConversationConflict();
    }
  }

  /// Keep cumulative usage and the last check's source. Undo contents live
  /// only with the corresponding memory, never in the public turn receipt.
  Map<String, String> _memoryReceipt(String sessionId, String questionId,
      int revision, Document receipt, Document usage, int attempts) {
    const key = 'personal-memory-report-v1';
    final raw = db.db.select(
        'SELECT state_value FROM web_state WHERE state_key=?',
        [key]).firstOrNull?['state_value'];
    Document last = {};
    if (raw is String) {
      try {
        final data = jsonDecode(raw);
        if (data is Document) last = data;
      } on FormatException {
        // A malformed old report must not prevent a new receipt.
      }
    }
    final calls = last['calls'] is int ? last['calls'] as int : 0;
    // Older turns may finish after a subsequent question. Their actual
    // usage still counts, but must not overwrite the newer turn's result.
    final late =
        last['sourceRevision'] is int && last['sourceRevision'] > revision;
    const tokens = ['inputTokens', 'outputTokens', 'cacheReadTokens'];
    final report = <String, dynamic>{
      'calls': calls + attempts,
      for (final field in tokens)
        if (attempts == 0 && last[field] is int)
          field: last[field]
        else if (usage['requestCount'] == attempts &&
            usage[field] is int &&
            (calls == 0 || last[field] is int))
          field: (calls == 0 ? 0 : last[field] as int) + (usage[field] as int),
      if (late) ...{
        for (final field in [
          'time',
          'sessionId',
          'messageId',
          'sourceRevision',
          'added',
          'updated',
          'duplicates',
          'protected',
          'protectedIds',
          'status'
        ])
          if (last.containsKey(field)) field: last[field],
      } else ...{
        'time': DateTime.now().millisecondsSinceEpoch,
        'sessionId': sessionId,
        'messageId': questionId,
        'sourceRevision': revision,
        for (final field in ['added', 'updated', 'duplicates', 'protected'])
          if (receipt[field] is int && receipt[field] > 0)
            field: receipt[field],
        if (receipt['protectedIds'] != null)
          'protectedIds': receipt['protectedIds'],
        if (receipt['status'] is String)
          'status': receipt['status']
        else if (receipt['stopped'] == true)
          'status': '已停止'
        else if (receipt['invalid'] == true)
          'status': '提取结果无效'
        else if (receipt['failed'] == true)
          'status': '检查失败',
      },
    };
    return {key: jsonEncode(report)};
  }

  Future<void> _reportMemorySkipped({
    required String sessionId,
    required String questionId,
    required int revision,
    required String status,
    required bool Function() authorized,
  }) =>
      _writeManagedState(() => authorized()
          ? _memoryReceipt(
              sessionId, questionId, revision, {'status': status}, const {}, 0)
          : <String, String>{});

  Future<Document> _extractMemory({
    required bool managed,
    required _MemorySource source,
    required String deviceId,
    required String deviceName,
    required Document provider,
    required List<String> sentences,
    required Document? comparisonProvider,
    required Map<String, String> comparison,
    required bool Function() comparisonAllowed,
    required String rules,
    required Completer<void> stop,
    required bool Function() authorized,
    required bool Function() allowed,
  }) async {
    final usage = ModelUsage();
    final review = AutomaticMemory();
    // A second service never receives an old memory. If extraction is
    // assigned elsewhere, only the original chat provider can compare the
    // selected facts to text it already received during this exact turn.
    final compare = comparisonProvider != null && comparison.isNotEmpty;
    final together = compare &&
        const ['id', 'baseUrl', 'protocol', 'model', 'apiKey']
            .every((key) => provider[key] == comparisonProvider[key]);
    final ids = comparison.keys.toList();
    bool current() =>
        !stop.isCompleted &&
        authorized() &&
        allowed() &&
        (!compare || comparisonAllowed());
    void check() {
      if (!current()) throw const ConversationConflict();
      _verifyMemorySource(source);
    }

    var attempts = 0;
    Future<String> ask(Document target, String prompt, Document data) {
      check();
      return _completeOnce(
          provider: target,
          beforeFirstSend: () async {
            check();
            attempts++;
          },
          usage: usage,
          allowed: current,
          abort: stop.future,
          maxTokens: null,
          timeout: chatIdleTimeout,
          systemPrompt: prompt,
          messages: [
            {'role': 'user', 'content': jsonEncode(data)}
          ]);
    }

    // Requests use the ordinary stream idle timeout. A long but advancing
    // response remains valid. Revocation still cancels an idle connection.
    final watch = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!current()) {
        timer.cancel();
        if (!stop.isCompleted) stop.complete();
      }
    });
    final unsubscribe = auth.onCredentialsChanged(authorized);
    try {
      final prompt = '${rules.isEmpty ? MemoryEvidence.defaultRules : rules} '
          '${MemoryEvidence.constraints}${together ? MemoryEvidence.relations : ''}';
      final input = MemoryEvidence.input(sentences);
      if (together) input['memories'] = comparison.values.toList();
      String raw;
      try {
        raw = await ask(provider, prompt, input);
      } on ModelInputTooLarge {
        // A reading aid must never displace actual evidence. Only retry
        // a local preflight, never a request already sent to the provider.
        if (attempts != 0 || input.remove('clauseGuide') == null) rethrow;
        raw = await ask(provider, prompt, input);
      }
      var selected = MemoryEvidence.selected(raw, sentences,
          comparisonIds: together ? ids : const [], original: source.question);
      if (compare && !together && selected.isNotEmpty) {
        final decision =
            await ask(comparisonProvider, MemoryEvidence.comparisonRules, {
          'facts': [
            for (final fact in selected)
              {'text': fact.text, 'correction': fact.correction}
          ],
          'memories': comparison.values.toList(),
        });
        selected = MemoryEvidence.reconciled(decision, selected, ids);
      }
      int? seq;
      void save() {
        check();
        if (selected.isEmpty) return;
        review.prepare(db, selected,
            sessionId: source.session,
            messageId: source.questionId,
            revision: source.revision);
        if (review.changes.isNotEmpty) {
          seq = db.putReadingDataRecordsInTxn(
              kind: 'memories',
              incomingRecords: review.changes,
              sourceDevice: deviceId);
        }
      }

      await _writeManagedState(() {
        save();
        return {
          for (final entry in review.locals.entries)
            'personal-memory-v1.${entry.key}': jsonEncode(entry.value),
          if (managed)
            ..._memoryReceipt(source.session, source.questionId,
                source.revision, review.receipt, usage.totals, attempts),
        };
      });
      if (seq != null) {
        eventBus.publish(CloudSyncEvent(
            seq: seq!,
            sourceDevice: deviceId,
            sourceName: deviceName,
            changes: [
              for (final id in review.changes.keys)
                {
                  'type': 'reading_data.updated',
                  'kind': 'memories',
                  'itemKey': id
                }
            ],
            timestampMs: DateTime.now().millisecondsSinceEpoch));
      }
      return {
        ...review.receipt,
        'sessionId': source.session,
        'messageId': source.questionId,
        'usage': usage.totals
      };
    } catch (error) {
      final failure = {
        'failed': true,
        if (stop.isCompleted ||
            error is ConversationConflict ||
            error is ServicesChanged)
          'stopped': true,
        if (error is ModelInputTooLarge)
          'status': '检查所需内容超过当前模型窗口，未修改记忆'
        else if (error is AiFailure && error.code == 'model_length')
          'status': '检查输出未完成，未修改记忆'
        else if (error is FormatException && error is! AiFailure)
          'invalid': true,
        'sessionId': source.session,
        'messageId': source.questionId,
        'usage': usage.totals,
      };
      if (managed && authorized()) {
        await _writeManagedState(() => authorized()
            ? _memoryReceipt(source.session, source.questionId, source.revision,
                failure, usage.totals, attempts)
            : <String, String>{});
      }
      return failure;
    } finally {
      watch.cancel();
      unsubscribe();
    }
  }
}
