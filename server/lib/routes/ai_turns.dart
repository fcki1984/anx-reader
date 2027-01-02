part of 'ai_routes.dart';

bool _invitesThoughtAi(String? text) =>
    text != null &&
    text.trim().toLowerCase() != '@ai' &&
    RegExp(r'(^|\s)@ai(?![a-z0-9_.-])', caseSensitive: false).hasMatch(text);

/// A submission is durable as soon as the question and its receipt commit.
/// The HTTP consumer may go away at any point, even before the first byte.
extension _BackgroundReplies on AiAndServicesRoutes {
  static final _id = RegExp(r'^[a-zA-Z0-9_-]{16,80}$');

  bool _busy(String sessionId, {AiTurn? except}) =>
      _running.values.any((task) => task.sessionId == sessionId) ||
      _activeTurns.values.any((turn) =>
          turn != except && !turn.settled && turn.sessionId == sessionId);

  // A background badge needs just the message links. Avoid decoding every
  // tool timeline on each poll. Only scoped views and retries need the seal.
  static const _viewFields = '''
    submission_id, request_id, session_id, question_id, book_key, note_key,
    thought_id, cfi, operation_id, status, seq, unread, updated_at_ms,
    retry_sealed IS NOT NULL AS retry_available''';
  static const _alertSnapshot = r'''
    json_object('messageId', json_extract(snapshot, '$.messageId'),
                'retryMessageId', json_extract(snapshot, '$.retryMessageId'))
    AS snapshot''';

  Document _turnView(Map row, String device,
      {bool detail = false, bool summary = false}) {
    final id = row['submission_id'];
    final active = _activeTurns[id];
    final data =
        (!summary && row['status'] == 'running' ? active?.live : null) ??
            jsonDecode(row['snapshot']) as Document;
    final sessionId = row['session_id'];
    final noteKey = row['note_key'];
    final result = <String, dynamic>{
      if (!summary) ...data,
      if (summary && data['retryMessageId'] != null)
        'retryMessageId': data['retryMessageId'],
      if (summary && data['messageId'] != null) 'messageId': data['messageId'],
      'submissionId': id,
      'requestId': row['request_id'],
      'status': row['status'],
      'seq': row['seq'],
      'unread': row['unread'] == 1,
      'updatedAtMs': row['updated_at_ms'],
      'canStop': row['status'] == 'running' &&
          active?.deviceId == device &&
          !active!.stop.isCompleted,
      'canRetryReadOnly':
          row['status'] != 'running' && row['retry_available'] == 1,
      if (sessionId != null) 'sessionId': sessionId,
      if (row['question_id'] != null) 'questionId': row['question_id'],
      if (row['book_key'] != null) 'bookKey': row['book_key'],
      if (noteKey != null) ...{
        'thoughtId': row['thought_id'],
        'cfi': row['cfi'],
        'operationId': row['operation_id'],
      },
    };
    result.remove('_titleFrom');
    result.remove('_titleTo');
    if (!summary && sessionId != null && result['canRetryReadOnly'] == true) {
      result.addAll(AiTurn.retryScopeFor(db, configStore.vault, row, data));
    }
    if (detail && sessionId != null) {
      final current = db.db.select(
          'SELECT payload_json,server_seq FROM ai_sessions WHERE session_id=? AND is_deleted=0',
          [sessionId]).firstOrNull;
      if (current != null) {
        final revision = current['server_seq'] as int;
        result['revision'] = revision;
        result['session'] = ConversationCodec.web(
            jsonDecode(current['payload_json']), revision);
      }
    }
    if (detail && noteKey != null) {
      final question = db.getNote(noteKey);
      if (question != null && !question.record.isDeleted)
        result['thoughtNote'] = question.toApiJson();
    }
    return result;
  }

  Response _listTurns(Request req) {
    final device = requirePrincipal(req).deviceId;
    final params = req.url.queryParameters;
    final submission = params['submissionId'];
    final session = params['sessionId'];
    final book = params['bookKey'], cfi = params['cfi'];
    final summary =
        submission == null && session == null && book == null && cfi == null;
    final String where;
    final parameters = <String>[];
    if (summary) {
      where = "unread=1 OR status='running'";
    } else if (submission != null) {
      where = 'submission_id=?';
      parameters.add(submission);
    } else if (session != null) {
      where = 'session_id=?';
      parameters.add(session);
    } else if (book != null && cfi != null) {
      where = 'book_key=? AND cfi=? AND note_key IS NOT NULL';
      parameters.addAll([book, cfi]);
    } else {
      return jsonError(400, 'bad_scope', '请指定会话或想法位置。');
    }
    final snapshot = summary ? _alertSnapshot : 'snapshot, retry_sealed';
    final rows = db.db.select(
        'SELECT $_viewFields, $snapshot FROM ai_turns WHERE $where ORDER BY updated_at_ms DESC,rowid DESC',
        parameters);
    return jsonOk({
      'turns': [
        for (final row in rows)
          _turnView(row, device, detail: submission != null, summary: summary),
      ]
    });
  }

  Future<Response> _readTurn(Request req) async {
    requirePrincipal(req);
    final body = await readJsonBody(req);
    if (body['submissionId'] is! String || body['seq'] is! int) {
      return jsonError(400, 'bad_receipt', '请核对回答编号和进度。');
    }
    var changed = false;
    final applied = await db.writeTxn(() {
      final values = [body['submissionId'], body['seq']];
      db.db.execute(
          "UPDATE ai_turns SET unread=0 WHERE submission_id=? AND seq=? AND status!='running' AND unread=1",
          values);
      changed = db.db.updatedRows == 1;
      return changed ||
          db.db
              .select(
                  "SELECT 1 FROM ai_turns WHERE submission_id=? AND seq=? AND status!='running'",
                  values)
              .isNotEmpty;
    });
    if (changed) eventBus.publishTurns(readOnly: true);
    return applied
        ? jsonOk({'ok': true})
        : jsonError(409, 'turn_changed', '回答状态已更新，请刷新。');
  }

  void _scopeRetry(AiTurn turn, Document body) {
    final prior = body['retryReadOnlyOf'];
    if (prior == null) return;
    if (prior is! String ||
        body['sessionWrite'] != null ||
        body['thoughtWrite'] != null) {
      throw const ConversationConflict();
    }
    final row = db.db.select(
        "SELECT * FROM ai_turns WHERE submission_id=? AND status!='running'",
        [prior]).firstOrNull;
    if (row == null ||
        row['session_id'] != turn.sessionId ||
        row['note_key'] != turn.noteKey ||
        row['question_id'] != turn.questionId)
      throw const ConversationConflict();
    final data = jsonDecode(row['snapshot']) as Document;
    if (turn.sessionId != null &&
        (data['messageId'] ?? data['retryMessageId'] ?? turn.questionId) !=
            body['retryMessageId']) {
      throw const ConversationConflict();
    }
    turn.loadFailures(prior, row, data);
  }

  /// Pin the resolved route to the question as well as the eventual answer.
  /// A failed first response must never move a chat to a new default.
  void _pinQuestion(Document body, Document write) {
    // Opting in to send an original PDF page binds it to a user-confirmed
    // model. Supplying the current default here would bypass that check.
    if (body['pdfImagePage'] != null && body['chatTarget'] == null) {
      throw const ConversationConflict();
    }
    final provider =
        configStore.forScene('chat', providerId: body['providerId'] as String?);
    if (provider == null) return;
    final model = body['model']?.toString().trim();
    if (model != null &&
        model.isNotEmpty &&
        provider['model'] != model &&
        (provider['models'] as List?)?.contains(model) != true) return;
    final route = model == null || model.isEmpty
        ? provider
        : CloudServicesConfigStore.forModel(provider, model);
    final selected = jsonEncode(
        [route['id'], route['model'], route['baseUrl'], route['protocol']]);
    if (body['chatTarget'] != null && body['chatTarget'] != selected)
      throw const ConversationConflict();
    body['chatTarget'] = selected;
    write.addAll({
      '_model': route['model'],
      '_service': route['id'],
      '_modelSelection': 'explicit',
      '_modelEndpoint':
          '${CloudServicesConfigStore.endpointTag(route)}:${route['protocol']}',
    });
  }

  Future<void> _acceptQuestion(Request req, Document body, AiTurn turn) async {
    final principal = requirePrincipal(req);
    final sid = body['sessionId'];
    if (sid is! String ||
        sid.trim().isEmpty ||
        sid != sid.trim() ||
        sid.length > 16384 ||
        body['thought'] != null ||
        body['thoughtWrite'] != null) throw const ConversationConflict();
    turn.sessionId = sid;
    final write = body['sessionWrite'];
    final book = body['bookKey'] as String?;
    // A branch using the exact saved snapshot stays editable even after
    // rebuilding the index. Only a new selection needs a fresh lookup.
    final search = (book ?? '').isEmpty &&
            write is Document &&
            write['editMessageId'] == null &&
            body['selections'] != null
        ? await _resolveSearchPassages(body['selections'])
        : null;
    final now = DateTime.now().millisecondsSinceEpoch;
    int? published;
    await db.writeTxn(() {
      if (isReplying(sid)) throw const ConversationConflict();
      final raw = db.db.select(
          'SELECT server_seq,payload_json,is_deleted FROM ai_sessions WHERE session_id=?',
          [sid]).firstOrNull;
      if (raw?['is_deleted'] == 1) throw const ConversationConflict();
      final old =
          raw == null ? null : jsonDecode(raw['payload_json']) as Document;
      var revision = raw?['server_seq'] as int? ?? 0;
      // The author may have pressed Send as the first automatic title
      // arrived. Only the exact receipt of that metadata write permits this
      // rebase. append() still verifies the entire submitted transcript.
      final before = body['revision'];
      if (before is int &&
          before != revision &&
          (write == null || write is Document && write['revision'] == before) &&
          _onlyAutomaticTitle(sid, before, revision)) {
        body['revision'] = revision;
        if (write is Document) write['revision'] = revision;
      }
      final initial = body['initialTools'];
      if (initial != null) {
        if (raw != null ||
            write == null ||
            initial is! String ||
            initial.length > 1048576 ||
            jsonDecode(initial) is! Map ||
            db.db.select('SELECT 1 FROM web_state WHERE state_key=?',
                ['chat-tools-v1.$sid']).isNotEmpty) {
          throw const ConversationConflict();
        }
        published = db.webRevision + 1;
        db.setMeta('web_revision', '$published');
        db.db.execute(
            'INSERT INTO web_state(state_key,state_value,revision,session_id) VALUES(?,?,?,?)',
            ['chat-tools-v1.$sid', initial, published, sid]);
      }
      final draft = body['submittedDraft'];
      if (draft != null) {
        if (write == null ||
            draft is! Document ||
            draft['key'] is! String ||
            draft['previous'] is! String ||
            (draft['previous'] as String).isEmpty)
          throw const ConversationConflict();
        final key = draft['key'] as String;
        final base = key.replaceFirst(RegExp(r':\d+-\d+-\d+-\d+$'), '');
        final expected = jsonEncode(
            ['ai', raw == null ? '' : sid, raw == null ? book ?? '' : '']);
        if (base != 'draft.$expected') throw const ConversationConflict();
        db.db.execute(
            'DELETE FROM web_state WHERE state_key=? AND state_value=?',
            [key, draft['previous']]);
        if (db.db.updatedRows != 1) throw const ConversationConflict();
        db.db.execute(
            'INSERT OR REPLACE INTO web_sent_drafts(state_key,session_id,digest) VALUES(?,?,?)',
            [
              key,
              sid,
              sha256.convert(utf8.encode(draft['previous'])).toString()
            ]);
        published ??= db.webRevision + 1;
        db.setMeta('web_revision', '$published');
        db.setMeta('web_last_delete', '$published');
        turn.accepted['draftConsumed'] = true;
      }
      final Document session;
      if (write != null) {
        if (write is! Document ||
            write['id'] != sid ||
            write['messages'] is! List ||
            body['retryMessageId'] != null ||
            body['retryReadOnlyOf'] != null ||
            (body['revision'] ?? revision) != revision)
          throw const ConversationConflict();
        final saved = old == null
            ? const []
            : ConversationCodec.web(old, revision)['messages'] as List;
        final messages = write['messages'] as List;
        if (messages.length != saved.length + 1 ||
            messages.last is! Map ||
            messages.last['id'] is! String ||
            (messages.last['id'] as String).isEmpty ||
            messages.last['role'] != 'user' ||
            messages.whereType<Map>().where((m) => m['upload'] != null).length >
                1) {
          throw const ConversationConflict();
        }
        final payload = <String, dynamic>{
          for (final key in write.keys)
            if (!key.startsWith('_')) key: write[key],
          'createdAtMs': (write['createdAtMs'] as num?)?.toInt() ?? now,
          'updatedAtMs': now,
        };
        _pinQuestion(body, payload);
        final edited = write['editMessageId'];
        final source = edited == null
            ? null
            : saved.whereType<Document>().where((m) =>
                m['id'] == edited && m['role'] == 'user').firstOrNull;
        if (edited != null && source == null) throw const ConversationConflict();
        final origin = _submittedReadingOrigin(body, book ?? '',
            editedQuestion: source);
        if (origin != null) payload['_readingOrigin'] = origin;
        if (body['selections'] != null) {
          payload['_selection'] = _selectedPassages(
              body, book ?? '', messages.last['content'], edited: source, search: search);
        } else {
          final selection = _selectedPassage(body, book ?? '');
          if (source != null &&
              body['selectedText'] != null &&
              !ChatSelection.matchesEdit(
                  source['selection'], selection, messages.last['content'])) {
            throw const ConversationConflict();
          }
          if (selection != null) payload['_selection'] = selection;
        }
        if (principal.viaCookie && body['cloudMaintenance'] == true) {
          // A question may arrive from a tab that has not seen a pause,
          // discard or manual rebuild yet. Only the server can attach a
          // pending checkpoint here. Manual updates travel through PUT.
          payload.remove('contextSummary');
          payload.remove('contextSummaries');
          if (old != null) _adoptPreparedSummary(sid, old, revision, payload);
        }
        final normalized = ConversationCodec.append(old, payload, revision);
        revision = _writeSession(sid, normalized, principal.deviceId);
        session = ConversationCodec.web(normalized, revision);
        turn.questionId = session['messages'].last['id'];
      } else {
        if (old == null ||
            body['revision'] != revision ||
            body['retryMessageId'] == null) throw const ConversationConflict();
        session = ConversationCodec.web(old, revision);
        final index =
            ConversationCodec.questionForRetry(session, body['retryMessageId']);
        _checkSearchQuestion(body, session['messages'][index]);
        turn.questionId = session['messages'][index]['id'];
        _scopeRetry(turn, body);
        if (!_sameReadingOutline(body, session['messages'][index]['readingOrigin'])) {
          throw const _ReadingOutlineChanged();
        }
      }
      if ((session['bookKey'] ?? '') != (book ?? ''))
        throw const ConversationConflict();
      turn.accepted['session'] = session;
      turn.reserve(
          bookKey: book,
          revision: revision,
          retryMessageId: body['retryMessageId'] as String?);
      body['revision'] = revision;
    });
    if (published != null) {
      final tab = req.headers['x-anx-tab'] ?? '';
      eventBus.publishWebState(
          published!, RegExp(r'^[0-9a-f]{32}$').hasMatch(tab) ? tab : null);
    }
    if (write != null) {
      eventBus.publish(CloudSyncEvent(
          seq: body['revision'],
          sourceDevice: principal.deviceId,
          sourceName: principal.deviceName,
          changes: [
            {'type': 'ai.updated', 'sessionId': sid}
          ],
          timestampMs: now));
    }
  }

  // Legacy completed replies can contain either model text or a fallback
  // with identical wording. Only the tool receipts establish eligibility.
  // Bind consent to the latest attempt so a stale tab cannot ask twice.
  void _checkAskAgain(String noteKey, String operation, Object submission,
      List<CloudNoteRow> previous) {
    final attempts =
        db.db.select(r'''SELECT submission_id, operation_id, status,
                   retry_sealed IS NOT NULL AS retry_available,
                   json_extract(snapshot, '$.messageId') AS reply
              FROM ai_turns WHERE note_key=?
              ORDER BY updated_at_ms DESC,rowid DESC''', [noteKey]);
    final latest = attempts.firstOrNull;
    final completed = attempts.where((r) => r['status'] == 'done').firstOrNull;
    if (latest == null ||
        latest['submission_id'] != submission ||
        latest['operation_id'] != operation ||
        latest['status'] == 'running' ||
        latest['retry_available'] == 1 ||
        completed == null ||
        completed['operation_id'] != operation ||
        completed['retry_available'] == 1 ||
        completed['reply'] == null) throw const NoteWriteConflict();
    final reply = previous
        .where((n) => n.record.thoughtId == completed['reply'])
        .firstOrNull;
    final saved = reply?.toApiJson();
    final steps = saved?['toolSteps'];
    if (reply == null ||
        reply.record.versions?.pending == true ||
        saved?['interruption'] != null ||
        steps is! List ||
        !steps
            .whereType<Map>()
            .any((s) => s['status'] == 'skipped' || s['status'] == 'failed')) {
      throw const NoteWriteConflict();
    }
  }

  Future<void> _acceptThought(Request req, Document body, AiTurn turn) async {
    final thought = body['thought'];
    final book = body['bookKey'];
    final messages = body['messages'];
    if (book is! String ||
        book.isEmpty ||
        thought is! Map ||
        thought['operationId'] is! String ||
        !_id.hasMatch(thought['operationId']) ||
        body['scope'] != 'thought' ||
        body['sessionWrite'] != null ||
        body['submittedDraft'] != null ||
        body['sessionId'] != null ||
        body['initialTools'] != null ||
        body['retryMessageId'] != null ||
        req.headers.containsKey('x-anx-operation') ||
        req.headers.containsKey('x-anx-base-seq') ||
        messages is! List ||
        messages.isEmpty ||
        messages.last is! Map ||
        messages.last['role'] != 'user') throw const NoteWriteConflict();
    final operation = thought['operationId'] as String;
    final write = body['thoughtWrite'];
    void reserve(CloudNoteRow row) {
      final note = row.record;
      if (!matchesReadingEdition(db.getBook(book), body) ||
          note.bookKey != book ||
          note.cfi != thought['cfi'] ||
          note.isDeleted ||
          note.isAiThought ||
          note.thoughtId == null ||
          note.versions?.pending == true ||
          messages.last['content'] != note.readerNote ||
          !_invitesThoughtAi(note.readerNote) ||
          _running.values.any((t) => t.thoughtKey == note.noteKey) ||
          _activeTurns.values
              .any((t) => !t.settled && t.noteKey == note.noteKey)) {
        throw const NoteWriteConflict();
      }
      turn.noteKey = note.noteKey;
      _scopeRetry(turn, body);
      final previous = db
          .listNotes(bookKey: book)
          .where((n) =>
              n.record.cfi == note.cfi &&
              n.record.isAiThought &&
              n.record.replyTo == note.thoughtId)
          .toList();
      final askAgain = thought['askAgainOf'];
      if (askAgain != null) {
        if (write != null || body['retryReadOnlyOf'] != null)
          throw const NoteWriteConflict();
        _checkAskAgain(note.noteKey, operation, askAgain, previous);
      }
      if (previous.isNotEmpty) {
        if (write != null ||
            (turn.retryTools == null &&
                askAgain == null &&
                previous.any((n) => n.toApiJson()['interruption'] == null))) {
          throw const NoteWriteConflict();
        }
        turn.previousReplies = previous.map((n) => n.record.noteKey).toSet();
      }
      turn.accepted['thoughtNote'] = row.toApiJson();
      turn.reserve(
          bookKey: book,
          cfi: note.cfi,
          thoughtId: note.thoughtId,
          operationId: operation);
    }

    if (write != null) {
      if (write is! Document || write['fileSha256'] != body['fileSha256'])
        throw const NoteWriteConflict();
      await NotesRoutes(db: db, eventBus: eventBus)
          .saveAiQuestion(req, book, write, operation, reserve);
    } else {
      await db.writeTxn(() {
        final receipt = db.db.select(
            'SELECT note_key FROM web_note_receipts WHERE operation_id=?',
            [operation]).firstOrNull;
        final row = receipt == null ? null : db.getNote(receipt['note_key']);
        if (row == null) throw const NoteWriteConflict();
        reserve(row);
      });
    }
  }

  Future<Response> _submitTurn(Request req, Document body) async {
    final id = body['submissionId'];
    if (id is! String || !_id.hasMatch(id))
      return jsonError(400, 'bad_submission', '请核对本次发送编号。');
    final device = requirePrincipal(req).deviceId;
    final fingerprint =
        sha256.convert(utf8.encode(jsonEncode(body))).toString();
    // Concurrent retransmissions await the original commit. A receipt can
    // be read by another device, but replay cannot take over its stop button.
    while (_accepting.containsKey(id)) {
      await _accepting[id]!.future;
    }
    if (_closing) return jsonError(503, 'server_stopping', '服务正在停止，未发送本轮问题。');
    final saved = db.db.select(
        'SELECT $_viewFields, fingerprint, snapshot, retry_sealed FROM ai_turns WHERE submission_id=?',
        [id]).firstOrNull;
    if (saved != null) {
      if (saved['fingerprint'] != fingerprint)
        throw const ConversationConflict();
      return _eventResponse(Stream.value(
          _event('started', _turnView(saved, device, detail: true))));
    }
    final accepted = _accepting[id] = Completer<void>();
    final turn = AiTurn(db, id, fingerprint, device, configStore.vault);
    try {
      if (body['thought'] != null) {
        await _acceptThought(req, body, turn);
      } else {
        await _acceptQuestion(req, body, turn);
      }
      _activeTurns[id] = turn;
      eventBus.publishTurns();
    } on _ReadingOutlineChanged catch (e) {
      return e.response;
    } on FormatException {
      return jsonError(400, 'invalid_message', '请检查消息、图片和工具配置。');
    } on TypeError {
      return jsonError(400, 'invalid_message', '请检查消息和发送设置。');
    } finally {
      _accepting.remove(id);
      accepted.complete();
    }

    var detached = false;
    final events = StreamController<List<int>>(onCancel: () {
      detached = true;
    });
    events.add(_event('started', turn.accepted));
    turn.accepted.clear();
    body.remove('submittedDraft');
    body.remove('sessionWrite');
    body.remove('thoughtWrite');
    unawaited(() async {
      void failed(Document details) {
        if (turn.settled) return;
        if (turn.stop.isCompleted) {
          turn.finish('stopped');
          if (!detached)
            events.add(_event('stopped',
                {'interruption': 'stopped', 'text': '', 'citations': []}));
        } else {
          turn.finish('failed', error: details);
          if (!detached) events.add(_event('error', details));
        }
      }

      try {
        final response = await _generateChat(req, body, turn: turn);
        if (response.statusCode != 200) {
          final data = jsonDecode(await response.readAsString());
          failed({
            'stage': 'settings',
            'code': data['error'],
            'message': data['message']
          });
        } else {
          // Always drain the producer, even if Shelf has lost the client.
          await for (final chunk in response.read()) {
            if (!detached) events.add(chunk);
          }
        }
      } on _SelectionChanged {
        failed({
          'stage': 'session',
          'code': _SelectionChanged.code,
          'message': _SelectionChanged.message,
        });
      } on NoteWriteConflict {
        failed({
          'stage': 'session',
          'code': 'note_changed',
          'message': '该想法已变动，请核对后重试。'
        });
      } on ConversationConflict {
        failed({
          'stage': 'session',
          'code': 'conversation_changed',
          'message': '会话或授权已变化，请刷新后重试。'
        });
      } on ServicesChanged {
        failed({
          'stage': 'settings',
          'code': 'services_changed',
          'message': '云端服务配置已变化，请重新确认。'
        });
      } catch (_) {
        failed({
          'stage': 'server',
          'code': 'prepare_failed',
          'message': '未能准备本轮对话，请核对设置后重试。'
        });
      } finally {
        _activeTurns.remove(id);
        turn.drained.complete();
        eventBus.publishTurns();
        await events.close();
      }
    }());
    return _eventResponse(events.stream);
  }

  List<int> _event(String name, Document data) =>
      utf8.encode('event: $name\ndata: ${jsonEncode(data)}\n\n');

  Response _eventResponse(Stream<List<int>> stream) =>
      Response.ok(stream, headers: const {
        'content-type': 'text/event-stream; charset=utf-8',
        'cache-control': 'no-cache, no-transform',
        'connection': 'keep-alive',
        'x-accel-buffering': 'no',
      }, context: const {
        'shelf.io.buffer_output': false
      });
}
