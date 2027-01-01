import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart' show DeepCollectionEquality;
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
  List? _pendingSteps;
  final _text = StringBuffer();
  final _clock = Stopwatch()..start();
  bool _settled = false;
  bool get settled => _settled;
  final _failed = <Document>[];
  String? _sealed;
  bool _failuresChanged = false;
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
    _failed.add({
      'name': name,
      'args': jsonDecode(jsonEncode(args)),
      'scope': scope,
    });
    _failuresChanged = true;
    // A parallel batch can settle after its last public progress event.
    _dirty = true;
  }

  // A later successful query resolves only failures for the exact same
  // arguments and grant. The public timeline still shows every attempt.
  void rememberRecovery(String name, Document args, String scope) {
    if (_settled || _failed.isEmpty) return;
    final count = _failed.length;
    _failed.removeWhere((q) =>
        q['name'] == name &&
        q['scope'] == scope &&
        const DeepCollectionEquality().equals(q['args'], args));
    if (_failed.length != count) {
      _failuresChanged = true;
      _dirty = true;
    }
  }

  void _sealFailures() {
    if (!_failuresChanged) return;
    _failuresChanged = false;
    if (_failed.isEmpty) {
      _sealed = null;
      return;
    }
    try {
      _sealed =
          jsonEncode(_vault.seal({'id': submissionId, 'queries': _failed}));
    } on Object {
      // A key or permission error must not lose the answer or expose a
      // partial replay. A later checkpoint may be able to seal the full set.
      _sealed = null;
      _failuresChanged = true;
    }
  }

  void loadFailures(String prior, Map row, Document data) {
    _replay = _openFailures(_vault, prior, row, data);
  }

  /// Older questions have no readingOrigin. An exact retry can still recover
  /// the position of a failed implicit chapter read from its sealed scope.
  /// replayQueries checks the entire scope again after live grant checks.
  String? retryChapterCfi(String bookKey, String? fileSha256) {
    if (bookKey.isEmpty || fileSha256 == null || fileSha256.isEmpty)
      return null;
    for (final query in _replay ?? const <Document>[]) {
      final args = query['args'] as Document;
      if (query['name'] != 'read_chapter' ||
          args['href'] != null ||
          args['page'] != null ||
          args['chapterId'] != null) continue;
      final scope = jsonDecode(query['scope']);
      if (scope is! List ||
          scope.length != 3 ||
          scope[0] != bookKey ||
          scope[1] != fileSha256 ||
          scope[2] is! String?) throw const ConversationConflict();
      return scope[2] as String?;
    }
    return null;
  }

  static List<Document> _openFailures(
      ServiceVault vault, String prior, Map row, Document data) {
    final steps = data['toolSteps'];
    if (row['retry_sealed'] == null || steps is! List) {
      throw const ConversationConflict();
    }
    final Document saved;
    try {
      saved = vault.open(jsonDecode(row['retry_sealed']));
    } on Object {
      throw const ConversationConflict();
    }
    final failed = {
      for (final step in steps.whereType<Map>())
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
    return queries.cast<Document>();
  }

  /// A retry must let the reader confirm the original editions, without
  /// revealing query arguments, the search provider, or the agent's route.
  /// This projection is for display only. replayQueries still checks the
  /// complete sealed scope and every live grant before running any lookup.
  static Document retryScopeFor(
      CloudDatabase db, ServiceVault vault, Map row, Document data) {
    const searches = {'search_book', 'search_notes'};
    final names = data['retryToolNames'];
    final steps = data['toolSteps'];
    final hasBookQuery = names is List
        ? names.any(searches.contains)
        : steps is List &&
            steps.whereType<Map>().any((step) =>
                step['status'] == 'failed' && searches.contains(step['name']));
    if (!hasBookQuery) return const {};

    const unknown = {'canRetryReadOnly': false, 'retryScopeIssue': 'unknown'};
    const unavailable = {
      'canRetryReadOnly': false,
      'retryScopeIssue': 'unavailable'
    };
    try {
      final queries = _openFailures(vault, row['submission_id'], row, data);
      final toolNames = queries.map((q) => q['name']).toSet().toList();
      final scopes = {
        for (final q in queries)
          if (searches.contains(q['name'])) (q['name'], q['scope'] as String),
      };
      // An older receipt can also contain an invalid, non-retryable query.
      if (scopes.isEmpty) return {'retryToolNames': toolNames};
      List? range;
      for (final (name, scope) in scopes) {
        final decoded = jsonDecode(scope);
        // queryScope stores an additional agent route only for book text.
        if (decoded is! List ||
            decoded.length != (name == 'search_book' ? 5 : 4) ||
            decoded[0] is! String ||
            decoded[0] != (row['book_key'] ?? '') ||
            decoded[1] is! String? ||
            decoded[2] is! bool ||
            decoded[3] is! List) return unknown;
        final books = decoded.sublist(0, 4);
        range ??= books;
        if (!const DeepCollectionEquality().equals(range, books))
          return unknown;
      }
      final attached = range![0] as String;
      final library = range[2] as bool;
      final selected = range[3] as List;
      if (library && selected.isNotEmpty ||
          !library && selected.isEmpty && attached.isEmpty) return unknown;
      String? title(String key, String? sha) {
        final current = db.db.select(
            'SELECT title, file_sha256 FROM books WHERE book_key=? AND is_deleted=0',
            [key]).firstOrNull;
        return current != null && current['file_sha256'] == sha
            ? current['title'] as String
            : null;
      }

      if (attached.isNotEmpty && title(attached, range[1]) == null) {
        return unavailable;
      }
      final otherBooks = <Document>[];
      final seen = {attached};
      for (final pair in selected) {
        if (pair is! String) return unknown;
        final book = jsonDecode(pair);
        if (book is! List ||
            book.length != 2 ||
            book[0] is! String ||
            book[1] is! String ||
            book[0].isEmpty ||
            book[1].isEmpty ||
            !seen.add(book[0])) return unknown;
        final label = title(book[0], book[1]);
        if (label == null) return unavailable;
        otherBooks
            .add({'bookKey': book[0], 'fileSha256': book[1], 'title': label});
      }
      return {
        'retryToolNames': toolNames,
        'retryScope': {'library': library, 'otherBooks': otherBooks},
      };
    } on ConversationConflict {
      return unknown;
    } on FormatException {
      return unknown;
    }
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

  /// Coalesce bursts of deltas or full tool snapshots. A reconnect to this
  /// process and any terminal event always see the latest complete snapshot.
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
        final steps = data['steps'];
        if (steps is! List) return;
        _pendingSteps = steps;
        // A later tool call can identify text already streamed as progress.
        // Transfer it to the timeline and clear the answer atomically.
        if (data['resetText'] == true) {
          _text.clear();
        } else if (_snapshot.containsKey('toolSteps') &&
            _clock.elapsedMilliseconds < 500) {
          _dirty = true;
          return;
        }
      case 'citations':
        if ((data['citations'] as List).isEmpty) return;
        _snapshot['citations'] = data['citations'];
      case 'started':
        if (data['memoryCount'] == null) return;
        _snapshot['memoryCount'] = data['memoryCount'];
      case 'error':
        if (data['usage'] is Document) _snapshot['usage'] = data['usage'];
        finish('failed', error: data);
        return;
      case 'stopped':
        if (data['usage'] is Document) _snapshot['usage'] = data['usage'];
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

  // Sanitize each checkpoint once. Streaming sends full ordered snapshots,
  // so processing every prefix would repeatedly scan the entire history.
  void _collectSteps() {
    if (_pendingSteps == null) return;
    _snapshot['toolSteps'] = messageToolReceipts(
        const {'type': 'ai'}, _pendingSteps,
        allowLegacy: false);
    _pendingSteps = null;
  }

  Document get live {
    _collectSteps();
    return {..._snapshot, if (_text.isNotEmpty) 'text': _text.toString()};
  }

  /// Called in the same DB transaction as saving a reply. On rollback an
  /// error may still be recorded against the original running receipt.
  void saveReply(String messageId,
      {int? revision, String? interruption, Map? error, Document? assistance}) {
    _collectSteps();
    final data = {
      ..._snapshot,
      'messageId': messageId,
      if (assistance != null) 'assistance': assistance,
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
    _sealFailures();
    if (_sealed != null) {
      snapshot['retryToolNames'] =
          _failed.map((q) => q['name']).toSet().toList();
    }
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
