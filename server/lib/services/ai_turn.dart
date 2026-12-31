import 'dart:async';
import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../db/cloud_database.dart';
import 'ai_failure.dart';
import 'conversation_codec.dart';
import 'model_transport.dart' show readOnlyQueryTools;
import 'service_vault.dart';
import 'tool_receipts.dart';

/// The stream is an observer. The receipt is owned by the cloud library.
/// It never contains an HTTP request, raw tool arguments or a provider error.
class AiTurn {
  AiTurn(
      this.db, this.submissionId, this.fingerprint, this.deviceId, this._vault);
  final ServiceVault _vault;
  final CloudDatabase db;
  final String submissionId;
  final String fingerprint;
  final String deviceId;
  final String requestId = const Uuid().v4();
  final stop = Completer<void>();
  final drained = Completer<void>();
  bool _dirty = false;
  final Document _snapshot = {};
  final _text = StringBuffer();
  final _clock = Stopwatch()..start();
  bool _settled = false;
  bool get settled => _settled;
  final _failed = <Document>[];
  String? _sealed;
  List<Document>? _replay;
  Set<String>? get retryTools =>
      _replay?.map((q) => q['name'] as String).toSet();
  Set<String> previousReplies = const {};
  final accepted = <String, dynamic>{};
  String? sessionId;
  String? noteKey;
  String? questionId;
  // Private replay data is sealed separately from the public receipt. Never
  // retry malformed inputs, disallowed operations or unauthorised queries.
  void rememberFailure(
      String name, Document args, AiFailure error, String scope) {
    if (_settled ||
        !readOnlyQueryTools.contains(name) ||
        (error.code != 'tool_failed' &&
            !error.code.startsWith('agent_') &&
            !error.code.startsWith('search_')) ||
        error.code == 'search_query') {
      return;
    }
    final query = {'name': name, 'args': args, 'scope': scope};
    if (jsonEncode(query).length > 65536) return;
    _failed.add(query);
    try {
      _sealed =
          jsonEncode(_vault.seal({'id': submissionId, 'queries': _failed}));
    } on Exception {
      // A broken vault must not turn a recoverable tool error into a lost
      // answer. Only offer a replay if the complete set can be recovered.
      _sealed = null;
    }
  }

  void loadFailures(String prior, Map row, Document data) {
    if (row['retry_sealed'] == null) throw const ConversationConflict();
    final Document saved;
    try {
      saved = _vault.open(jsonDecode(row['retry_sealed']));
    } on Object {
      throw const ConversationConflict();
    }
    final failed = {
      for (final step
          in (data['toolSteps'] as List? ?? const []).whereType<Map>())
        if (step['status'] == 'failed') step['name']
    };
    final queries = saved['queries'];
    if (saved['id'] != prior ||
        queries is! List ||
        queries.isEmpty ||
        queries.any((q) =>
            q is! Document ||
            !failed.contains(q['name']) ||
            !readOnlyQueryTools.contains(q['name']) ||
            q['args'] is! Document ||
            q['scope'] is! String)) {
      throw const ConversationConflict();
    }
    _replay = queries.cast<Document>();
  }

  List<({String name, Document args})> replayQueries(
      String Function(String, Document) scope) {
    return [
      for (final q in _replay ?? const <Document>[])
        if (q['scope'] == scope(q['name'], q['args']))
          (name: q['name'] as String, args: q['args'] as Document)
        else
          throw const ConversationConflict()
    ];
  }

  void reserve(
      {String? bookKey,
      String? cfi,
      String? thoughtId,
      String? operationId,
      String? retryMessageId,
      int? revision}) {
    if (retryMessageId != null) {
      _snapshot['retryMessageId'] = retryMessageId;
      accepted['retryMessageId'] = retryMessageId;
    }
    if (revision != null) _snapshot['revision'] = revision;
    if (accepted['draftConsumed'] == true) _snapshot['draftConsumed'] = true;
    db.db.execute('''
      INSERT INTO ai_turns(submission_id,request_id,fingerprint,session_id,
        question_id,note_key,book_key,cfi,thought_id,operation_id,
        status,seq,updated_at_ms,snapshot)
      VALUES (?,?,?,?,?,?,?,?,?,?,'running',1,?,?)
    ''', [
      submissionId,
      requestId,
      fingerprint,
      sessionId,
      questionId,
      noteKey,
      bookKey,
      cfi,
      thoughtId,
      operationId,
      DateTime.now().millisecondsSinceEpoch,
      jsonEncode(_snapshot),
    ]);
    accepted.addAll({
      'requestId': requestId,
      'submissionId': submissionId,
      if (revision != null) 'revision': revision,
    });
  }

  /// Checkpoint visible text at most twice a second and immediately on
  /// changes of phase. A reconnect to this process sees the latest deltas.
  void record(String event, Document data) {
    if (_settled) return;
    switch (event) {
      case 'delta':
        final first = _text.isEmpty;
        _text.write(data['text']);
        if (!first && _clock.elapsedMilliseconds < 500) {
          _dirty = true;
          return;
        }
      case 'toolSteps':
        _snapshot['toolSteps'] = messageToolReceipts(
            const {'type': 'ai'}, data['steps'],
            allowLegacy: false);
      case 'citations':
        if ((data['citations'] as List).isEmpty) return;
        _snapshot['citations'] = data['citations'];
      case 'started':
        if (data['memoryCount'] == null) return;
        _snapshot['memoryCount'] = data['memoryCount'];
      case 'error':
        finish('failed', error: data);
        return;
      case 'stopped':
        finish(
            data['interruption'] == 'interrupted' ? 'interrupted' : 'stopped');
        return;
      default:
        return;
    }
    _checkpoint();
  }

  void _checkpoint() {
    _write('running', live);
    _dirty = false;
    _clock.reset();
  }

  // Also persist the trailing packet when the upstream goes silent.
  void flushPending() {
    if (!_settled && _dirty && _clock.elapsedMilliseconds >= 500) _checkpoint();
  }

  void interruptForShutdown() {
    if (!_settled) {
      finish('interrupted', error: {
        'stage': 'server',
        'code': 'server_interrupted',
        'message': '服务正在停止，回答中断。已保留进度，未自动重发。',
      });
    }
    if (!stop.isCompleted) stop.complete();
  }

  Document get live =>
      {..._snapshot, if (_text.isNotEmpty) 'text': _text.toString()};

  /// Called in the same DB transaction as saving a reply. On rollback an
  /// error may still be recorded against the original running receipt.
  void saveReply(String messageId,
      {int? revision, String? interruption, Map? error}) {
    final data = {
      ..._snapshot,
      'messageId': messageId,
      if (revision != null) 'revision': revision
    };
    // The full reply, citations and tool details are already in chat/notes.
    // Keep only failures needed for an explicitly scoped retry.
    data.remove('citations');
    if (data['toolSteps'] is List) {
      final failed = (data['toolSteps'] as List)
          .where((s) => s['status'] == 'failed')
          .toList();
      if (failed.isEmpty) {
        data.remove('toolSteps');
      } else {
        data['toolSteps'] = failed;
      }
    }
    if (error != null) data['error'] = _safeError(error);
    if (!_write(interruption ?? 'done', data))
      throw const ConversationConflict();
  }

  void committed() => _settled = true;

  Document _safeError(Map error) {
    final code = error['code'] as String? ?? 'server_failed';
    return {
      'stage': error['stage'] ?? code.split('_').first,
      'code': code,
      'traceId': requestId,
      'message': error['message'],
    };
  }

  void finish(String status, {Map? error}) {
    if (_settled) return;
    _write(status, {...live, if (error != null) 'error': _safeError(error)});
    _settled = true;
  }

  bool _write(String status, Document snapshot) {
    db.db.execute("""
      UPDATE ai_turns SET status=?,seq=seq+1,updated_at_ms=?,unread=?,snapshot=?,retry_sealed=?
      WHERE submission_id=? AND status='running'
    """, [
      status,
      DateTime.now().millisecondsSinceEpoch,
      status == 'running' ? 0 : 1,
      jsonEncode(snapshot),
      _sealed,
      submissionId
    ]);
    return db.db.updatedRows == 1;
  }
}
