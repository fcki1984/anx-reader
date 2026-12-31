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

  /// Called within the same transaction as the memory write. Only counts
  /// are stored in the shared report. Never add private text to Web settings.
  Map<String, String> _memoryReceipt(
      _MemorySource source, Document receipt, Document usage) {
    Document read(String key) {
      final raw = db.db.select(
          'SELECT state_value FROM web_state WHERE state_key=?',
          [key]).firstOrNull?['state_value'];
      if (raw is String) {
        try {
          final data = jsonDecode(raw);
          if (data is Document) return data;
        } on FormatException {
          // A malformed optional report must not prevent a new receipt.
        }
      }
      return {};
    }

    const key = 'personal-memory-report-v1';
    final last = read(key);
    final calls = last['calls'] is int ? last['calls'] as int : 0;
    final report = <String, dynamic>{
      'time': DateTime.now().millisecondsSinceEpoch,
      'calls': calls + 1,
      for (final field in ['inputTokens', 'outputTokens', 'cacheReadTokens'])
        if (usage[field] is int && (calls == 0 || last[field] is int))
          field: (calls == 0 ? 0 : last[field] as int) + (usage[field] as int),
      for (final field in ['added', 'updated', 'duplicates', 'protected'])
        if (receipt[field] is int && receipt[field] > 0) field: receipt[field],
      if (receipt['stopped'] == true)
        'status': '已停止'
      else if (receipt['invalid'] == true)
        'status': '提取结果无效'
      else if (receipt['failed'] == true)
        'status': '检查失败',
    };
    final edits = {key: jsonEncode(report)};
    for (final id in [
      ...?receipt['ids'] as List?,
      ...?receipt['updatedIds'] as List?
    ]) {
      final k = 'personal-memory-v1.$id';
      final prior = read(k);
      edits[k] = jsonEncode({
        ...prior,
        'automatic': true,
        'session': source.session,
        'source': prior['source'] is String && prior['source'].isNotEmpty
            ? prior['source']
            : '自动记忆',
        'sourceRevision': source.revision,
      });
    }
    return edits;
  }

  Future<Document> _extractMemory({
    required bool managed,
    required _MemorySource source,
    required String deviceId,
    required String deviceName,
    required Document provider,
    required List<String> sentences,
    required String rules,
    required Completer<void> stop,
    required bool Function() authorized,
    required bool Function() allowed,
  }) async {
    final usage = ModelUsage();
    final review = AutomaticMemory();
    bool current() => !stop.isCompleted && authorized() && allowed();
    void check() {
      if (!current()) throw const ConversationConflict();
      _verifyMemorySource(source);
    }

    var called = false;
    // The stream's credential watcher ends with the reply. A separate
    // deadline also bounds a provider which never stops sending fragments.
    final watch = managed
        ? Timer.periodic(const Duration(seconds: 1), (timer) {
            if (timer.tick >= 60 || !current()) {
              timer.cancel();
              if (!stop.isCompleted) stop.complete();
            }
          })
        : null;
    final unsubscribe = managed ? auth.onCredentialsChanged(authorized) : null;
    try {
      check();
      called = true;
      final raw = await _completeOnce(
          provider: provider,
          usage: usage,
          allowed: current,
          abort: stop.future,
          systemPrompt:
              '${rules.isEmpty ? MemoryEvidence.defaultRules : rules} ${MemoryEvidence.constraints}',
          messages: [
            {
              'role': 'user',
              'content': jsonEncode({'sentences': sentences})
            }
          ]);
      final selected = MemoryEvidence.selected(raw, sentences);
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

      if (managed) {
        await _writeManagedState(() {
          save();
          return _memoryReceipt(source, review.receipt, usage.totals);
        });
      } else {
        await db.writeTxn(save);
      }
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
      return {...review.receipt, 'usage': usage.totals};
    } catch (error) {
      final failure = {
        'failed': true,
        if (stop.isCompleted ||
            error is ConversationConflict ||
            error is ServicesChanged)
          'stopped': true,
        if (error is FormatException) 'invalid': true,
        'usage': usage.totals,
      };
      if (managed && called && authorized()) {
        await _writeManagedState(() => authorized()
            ? _memoryReceipt(source, failure, usage.totals)
            : <String, String>{});
      }
      return failure;
    } finally {
      watch?.cancel();
      unsubscribe?.call();
    }
  }
}
