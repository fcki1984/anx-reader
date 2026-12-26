import 'dart:async';
import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import '../search/fts_service.dart';
import '../services/cloud_services_config.dart';
import 'api_helpers.dart';

/// Server-side AI streaming proxy, session persistence (Flutter `ai_sessions`
/// compatible), CRDT reading-data CRUD (roles, skills, memories, replacements,
/// glossaries, topics), and masked service configuration endpoints.
class AiAndServicesRoutes {
  AiAndServicesRoutes({
    required this.db,
    required this.eventBus,
    required this.fts,
    required this.configStore,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final CloudDatabase db;
  final CloudEventBus eventBus;
  final FtsSearchService fts;
  final CloudServicesConfigStore configStore;
  final http.Client _http;

  Router get router {
    final r = Router();

    // Masked AI / Translate / TTS service configuration
    r.get('/api/services/config', _getServicesConfig);
    r.put('/api/services/config', _putServicesConfig);
    r.post('/api/services/test-ai', _testAiProvider);

    // Unified cross-device preferences listing
    r.get('/api/preferences/all', _getAllPreferences);

    // AI sessions CRUD (shares `ai_sessions` table with Flutter CloudSyncEngine)
    r.get('/api/ai/sessions', _listSessions);
    r.put('/api/ai/sessions/<id>', _upsertSession);
    r.delete('/api/ai/sessions/<id>', _deleteSession);

    // Streaming AI chat proxy + context compression
    r.post('/api/ai/chat/stream', _streamChat);
    r.post('/api/ai/compress', _compressContext);

    // Friendly Reading Data CRUD backed by CRDT `ThoughtVersions`
    r.get('/api/reading-data/<kind>', _listReadingData);
    r.put('/api/reading-data/<kind>/<itemKey>', _upsertReadingData);
    r.delete('/api/reading-data/<kind>/<itemKey>', _deleteReadingData);

    return r;
  }

  Response _getServicesConfig(Request req) =>
      jsonOk(configStore.loadMaskedConfig());

  Future<Response> _putServicesConfig(Request req) async {
    final principal = requirePrincipal(req);
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }
    final (seq, masked) = await configStore.updateConfig(
      incoming: body,
      sourceDevice: principal.deviceId,
    );
    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: const [
          {'type': 'preferences.updated', 'group': CloudServicesConfigStore.prefGroup},
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    return jsonOk({'ok': true, 'seq': seq, 'config': masked});
  }

  Future<Response> _testAiProvider(Request req) async {
    Map<String, dynamic> body = const {};
    try {
      body = await readJsonBody(req);
    } catch (_) {}
    final providerId = body['providerId']?.toString();
    final provider = configStore.resolveAiProvider(providerId: providerId);
    if (provider == null) {
      return jsonError(400, 'no_ai_provider', 'No AI provider configured.');
    }
    final baseUrl = (provider['baseUrl'] ?? '').toString().trim();
    if (baseUrl.isEmpty) {
      return jsonError(400, 'missing_base_url', 'Provider Base URL is empty.');
    }
    final sw = Stopwatch()..start();
    try {
      final reply = await _completeOnce(
        provider: provider,
        systemPrompt: 'Reply with OK.',
        messages: const [
          {'role': 'user', 'content': 'Ping'},
        ],
        maxTokens: 24,
      );
      sw.stop();
      return jsonOk({
        'ok': true,
        'latencyMs': sw.elapsedMilliseconds,
        'model': provider['model'],
        'preview': reply.length > 120 ? '${reply.substring(0, 120)}…' : reply,
      });
    } catch (e) {
      sw.stop();
      return jsonError(502, 'ai_upstream_error', e.toString());
    }
  }

  Response _getAllPreferences(Request req) {
    final all = db.listAllPreferences();
    final out = <String, dynamic>{};
    for (final entry in all.entries) {
      // Never expose raw secrets stored inside cloud_services or private meta
      if (entry.key == CloudServicesConfigStore.prefGroup ||
          entry.key.startsWith('_')) {
        continue;
      }
      out[entry.key] = entry.value;
    }
    return jsonOk({'groups': out});
  }

  Response _listSessions(Request req) {
    final bookKeyFilter = req.url.queryParameters['bookKey']?.trim();
    final includeArchived = req.url.queryParameters['archived'] == 'true';
    final bundle = db.getAiHistoryBundle();
    final rawList = (bundle['conversations'] as List? ?? const []);
    final sessions = <Map<String, dynamic>>[];
    for (final raw in rawList) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      if (bookKeyFilter != null &&
          bookKeyFilter.isNotEmpty &&
          (m['bookKey']?.toString() ?? '') != bookKeyFilter) {
        continue;
      }
      if (!includeArchived && m['archived'] == true) {
        // Still allow client to filter archived locally when archived=all
      }
      sessions.add(m);
    }
    sessions.sort((a, b) {
      final pinA = a['pinned'] == true ? 1 : 0;
      final pinB = b['pinned'] == true ? 1 : 0;
      if (pinA != pinB) return pinB.compareTo(pinA);
      final tsA = (a['updatedAtMs'] as num?)?.toInt() ?? 0;
      final tsB = (b['updatedAtMs'] as num?)?.toInt() ?? 0;
      return tsB.compareTo(tsA);
    });
    return jsonOk({'sessions': sessions});
  }

  Future<Response> _upsertSession(Request req, String rawId) async {
    final principal = requirePrincipal(req);
    final id = decodePathParam(rawId).trim();
    if (id.isEmpty) {
      return jsonError(400, 'invalid_session_id', 'Session id is required.');
    }
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final payload = <String, dynamic>{
      ...body,
      'id': id,
      'createdAtMs': (body['createdAtMs'] as num?)?.toInt() ?? nowMs,
      'updatedAtMs': nowMs,
    };
    final seq = await _saveSessionInDb(
      sessionId: id,
      payload: payload,
      sourceDevice: principal.deviceId,
    );
    await fts.syncMetadataIndex();
    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {'type': 'ai.updated', 'sessionId': id},
        ],
        timestampMs: nowMs,
      ),
    );
    return jsonOk({'ok': true, 'seq': seq, 'session': payload});
  }

  Future<Response> _deleteSession(Request req, String rawId) async {
    final principal = requirePrincipal(req);
    final id = decodePathParam(rawId).trim();
    if (id.isEmpty) {
      return jsonError(400, 'invalid_session_id', 'Session id is required.');
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final seq = await db.writeTxn(() {
      final s = db.nextServerSeqForEntity(
        entityType: 'ai_history',
        entityKey: id,
        sourceDevice: principal.deviceId,
      );
      db.db.execute(
        'UPDATE ai_sessions SET is_deleted = 1, server_seq = ? WHERE session_id = ?',
        [s, id],
      );
      final meta = db.getPreferenceGroup('_ai_history_meta');
      final metaPayload = Map<String, dynamic>.from(
        (meta?['payload'] as Map?) ?? const {},
      );
      final tombstones = Map<String, dynamic>.from(
        (metaPayload['tombstones'] as Map?) ?? const {},
      );
      tombstones[id] = nowMs;
      metaPayload['tombstones'] = tombstones;
      db.upsertPreferenceInTxn(
        prefGroup: '_ai_history_meta',
        payload: metaPayload,
        hlc: db.nextServerHlc(nodeId: principal.deviceId),
        sourceDevice: principal.deviceId,
      );
      return s;
    });
    await fts.syncMetadataIndex();
    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {'type': 'ai.deleted', 'sessionId': id},
        ],
        timestampMs: nowMs,
      ),
    );
    return jsonOk({'ok': true, 'seq': seq, 'sessionId': id});
  }

  Future<int> _saveSessionInDb({
    required String sessionId,
    required Map<String, dynamic> payload,
    required String sourceDevice,
  }) {
    return db.writeTxn(() {
      final seq = db.nextServerSeqForEntity(
        entityType: 'ai_history',
        entityKey: sessionId,
        sourceDevice: sourceDevice,
      );
      final hlc = db.nextServerHlc(nodeId: sourceDevice);
      final title = payload['customTitle']?.toString().trim().isNotEmpty == true
          ? payload['customTitle'].toString().trim()
          : (payload['title']?.toString().trim().isNotEmpty == true
              ? payload['title'].toString().trim()
              : '新对话');
      db.db.execute(
        '''
        INSERT OR REPLACE INTO ai_sessions
          (session_id, book_key, title, pinned, archived, payload_json, hlc, is_deleted, server_seq)
        VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)
        ''',
        [
          sessionId,
          payload['bookKey']?.toString(),
          title,
          payload['pinned'] == true ? 1 : 0,
          payload['archived'] == true ? 1 : 0,
          jsonEncode(payload),
          hlc.encode(),
          seq,
        ],
      );
      return seq;
    });
  }

  Response _listReadingData(Request req, String rawKind) {
    final kind = decodePathParam(rawKind);
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,40}$').hasMatch(kind)) {
      return jsonError(400, 'invalid_kind', 'Invalid reading data kind.');
    }
    final raw = db.getReadingDataRecords(kind);
    final records = (raw['records'] as Map?)?.cast<String, dynamic>() ?? const {};
    final items = <Map<String, dynamic>>[];
    for (final entry in records.entries) {
      final v = entry.value;
      if (v is! Map) continue;
      try {
        final tv = ThoughtVersions.fromJson(v);
        if (tv.deleted) continue;
        final text = tv.visible;
        if (text == null || text.trim().isEmpty) continue;
        dynamic parsed;
        try {
          parsed = jsonDecode(text);
        } catch (_) {
          parsed = {'body': text};
        }
        items.add({
          'id': entry.key,
          'data': parsed,
          'hasConflict': tv.pending,
        });
      } catch (_) {}
    }
    return jsonOk({'kind': kind, 'items': items});
  }

  Future<Response> _upsertReadingData(
    Request req,
    String rawKind,
    String rawItemKey,
  ) async {
    final principal = requirePrincipal(req);
    final kind = decodePathParam(rawKind);
    final itemKey = decodePathParam(rawItemKey).trim();
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,40}$').hasMatch(kind) || itemKey.isEmpty) {
      return jsonError(400, 'invalid_params', 'Invalid kind or itemKey.');
    }
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }
    final dataObj = body['data'] ?? body;
    final encoded = dataObj is String ? dataObj : jsonEncode(dataObj);

    final seq = await db.writeTxn(() {
      final existing = _loadReadingVersions(kind, itemKey);
      final hlc = db.nextServerHlc(nodeId: principal.deviceId);
      final next = existing == null
          ? ThoughtVersions.initial(hlc, encoded)
          : existing.write(hlc, encoded);
      return db.putReadingDataRecordsInTxn(
        kind: kind,
        incomingRecords: {itemKey: next.toJson()},
        sourceDevice: principal.deviceId,
      );
    });
    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {'type': 'reading_data.updated', 'kind': kind, 'itemKey': itemKey},
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    return jsonOk({'ok': true, 'seq': seq, 'kind': kind, 'id': itemKey, 'data': dataObj});
  }

  Future<Response> _deleteReadingData(
    Request req,
    String rawKind,
    String rawItemKey,
  ) async {
    final principal = requirePrincipal(req);
    final kind = decodePathParam(rawKind);
    final itemKey = decodePathParam(rawItemKey).trim();
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,40}$').hasMatch(kind) || itemKey.isEmpty) {
      return jsonError(400, 'invalid_params', 'Invalid kind or itemKey.');
    }
    final seq = await db.writeTxn(() {
      final existing = _loadReadingVersions(kind, itemKey);
      final hlc = db.nextServerHlc(nodeId: principal.deviceId);
      final next = existing == null
          ? ThoughtVersions.initial(hlc, null)
          : existing.write(hlc, null);
      return db.putReadingDataRecordsInTxn(
        kind: kind,
        incomingRecords: {itemKey: next.toJson()},
        sourceDevice: principal.deviceId,
      );
    });
    return jsonOk({'ok': true, 'seq': seq, 'kind': kind, 'id': itemKey});
  }

  ThoughtVersions? _loadReadingVersions(String kind, String itemKey) {
    final rows = db.db.select(
      'SELECT payload_json FROM reading_data_items WHERE kind = ? AND item_key = ?',
      [kind, itemKey],
    );
    if (rows.isEmpty) return null;
    try {
      return ThoughtVersions.fromJson(
        jsonDecode(rows.first['payload_json'] as String) as Map,
      );
    } catch (_) {
      return null;
    }
  }

  List<Map<String, dynamic>> _activeReadingDataMaps(String kind) {
    final raw = db.getReadingDataRecords(kind);
    final records = (raw['records'] as Map?)?.cast<String, dynamic>() ?? const {};
    final out = <Map<String, dynamic>>[];
    for (final e in records.entries) {
      if (e.value is! Map) continue;
      try {
        final tv = ThoughtVersions.fromJson(e.value as Map);
        if (tv.deleted || tv.visible == null) continue;
        final decoded = jsonDecode(tv.visible!);
        if (decoded is Map) {
          out.add({'id': e.key, ...decoded.cast<String, dynamic>()});
        }
      } catch (_) {}
    }
    return out;
  }

  /// Streams an AI companion response via SSE (`event: citations`, `event: delta`,
  /// `event: done`, `event: error`) using the server-side configured LLM provider.
  Future<Response> _streamChat(Request req) async {
    final principal = requirePrincipal(req);
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }

    final providerId = body['providerId']?.toString();
    final provider = configStore.resolveAiProvider(providerId: providerId);
    if (provider == null ||
        (provider['baseUrl'] ?? '').toString().trim().isEmpty) {
      return jsonError(
        400,
        'ai_not_configured',
        '请先在「设置 → AI 供应商」中配置模型接口地址与密钥。',
      );
    }

    final modelOverride = body['model']?.toString().trim();
    final effectiveProvider = {
      ...provider,
      if (modelOverride != null && modelOverride.isNotEmpty)
        'model': modelOverride,
    };

    final rawMessages = (body['messages'] as List? ?? const [])
        .whereType<Map>()
        .map((m) => {
              'role': m['role']?.toString() ?? 'user',
              'content': m['content']?.toString() ?? '',
            })
        .where((m) => m['content']!.trim().isNotEmpty)
        .toList();
    if (rawMessages.isEmpty) {
      return jsonError(400, 'empty_messages', 'At least one message is required.');
    }

    final bookKey = body['bookKey']?.toString().trim() ?? '';
    final scope = (body['scope']?.toString().trim() ?? 'general').toLowerCase();
    final chapterTitle = body['chapterTitle']?.toString().trim() ?? '';
    final chapterText = body['chapterText']?.toString().trim() ?? '';
    final selectedText = body['selectedText']?.toString().trim() ?? '';
    final selectedCfi = body['selectedCfi']?.toString().trim() ?? '';
    final rolePrompt = body['rolePrompt']?.toString().trim() ?? '';
    final skillPrompt = body['skillPrompt']?.toString().trim() ?? '';
    final lastUserText = rawMessages.lastWhere(
      (m) => m['role'] == 'user',
      orElse: () => rawMessages.last,
    )['content']!;

    // Gather grounded context & clickable citations server-side
    final citations = <Map<String, dynamic>>[];
    final sysBuf = StringBuffer();
    sysBuf.writeln(
      '你是 Anx Reader 智能阅读伴侣。回答请准确、克制、结构清晰；'
      '引用下方提供的原书段落或笔记证据时，请使用 [1]、[2] 标注对应引文编号。',
    );
    if (rolePrompt.isNotEmpty) {
      sysBuf.writeln('\n【当前伴读角色】\n$rolePrompt');
    }
    if (skillPrompt.isNotEmpty) {
      sysBuf.writeln('\n【阅读技能指令】\n$skillPrompt');
    }

    // Personal memories
    final personalMems = _activeReadingDataMaps('memories');
    if (personalMems.isNotEmpty) {
      sysBuf.writeln('\n【读者个人记忆】');
      for (final mem in personalMems.take(8)) {
        final txt = (mem['body'] ?? mem['content'] ?? mem['name'] ?? '').toString().trim();
        if (txt.isNotEmpty) sysBuf.writeln('- $txt');
      }
    }

    Map<String, dynamic>? bookRow;
    if (bookKey.isNotEmpty) {
      bookRow = db.getBook(bookKey)?.toApiJson();
      if (bookRow != null) {
        final pct = ((bookRow['readingPercentage'] as num?)?.toDouble() ?? 0.0);
        sysBuf.writeln(
          '\n【当前书籍】《${bookRow['title']}》（作者：${bookRow['author'] ?? '未知'}，当前进度：${(pct * 100).round()}%）',
        );
        // Book memory & reading method if present
        final bookMems = _activeReadingDataMaps('book_memories')
            .where((m) => m['bookKey']?.toString() == bookKey || m['id']?.toString() == bookKey);
        for (final bm in bookMems.take(4)) {
          final txt = (bm['body'] ?? bm['summary'] ?? '').toString().trim();
          if (txt.isNotEmpty) sysBuf.writeln('【本书记忆】$txt');
        }
        final bookMethods = _activeReadingDataMaps('book_methods')
            .where((m) => m['bookKey']?.toString() == bookKey || m['id']?.toString() == bookKey);
        for (final mth in bookMethods.take(2)) {
          final txt = (mth['body'] ?? '').toString().trim();
          if (txt.isNotEmpty) sysBuf.writeln('【本书读法】$txt');
        }
      }
    }

    if (selectedText.isNotEmpty) {
      citations.add({
        'index': citations.length + 1,
        'bookKey': bookKey,
        'bookTitle': bookRow?['title'] ?? '',
        'chapter': chapterTitle.isNotEmpty ? chapterTitle : '选中段落',
        'locator': selectedCfi,
        'excerpt': selectedText.length > 260
            ? '${selectedText.substring(0, 260)}…'
            : selectedText,
      });
      sysBuf.writeln('\n[1] 读者当前选中的原句（$chapterTitle）：\n「$selectedText」');
    }

    if (chapterText.isNotEmpty &&
        (scope == 'current_chapter' || scope == 'read_so_far')) {
      final clipped = chapterText.length > 6000
          ? chapterText.substring(0, 6000)
          : chapterText;
      sysBuf.writeln('\n【当前章节正文（$chapterTitle）】\n$clipped');
    }

    // FTS5 retrieval for book / read_so_far / library scopes
    if (scope == 'read_so_far' || scope == 'whole_book' || scope == 'library') {
      if (bookKey.isNotEmpty) {
        await fts.indexBookIfNeeded(bookKey);
      } else {
        await fts.reindexLibrary(force: false);
      }
      final double? maxRatio = scope == 'read_so_far'
          ? (((bookRow?['readingPercentage'] as num?)?.toDouble() ?? 0.05)
              .clamp(0.05, 1.0))
          : null;
      if (scope == 'read_so_far') {
        sysBuf.writeln('【防剧透约束】仅允许基于读者已读范围内的内容回答，严禁剧透后续未读情节。');
      }
      final hits = fts.search(
        query: lastUserText,
        scope: 'passages',
        bookKey: scope == 'library' ? null : (bookKey.isNotEmpty ? bookKey : null),
        maxProgressRatio: maxRatio,
        relaxed: true,
        limit: 5,
      );
      if (hits.isNotEmpty) {
        sysBuf.writeln('\n【检索到的相关书内证据】');
        for (final h in hits) {
          final idx = citations.length + 1;
          final excerpt = '${h.snippetPre}${h.snippetMatch}${h.snippetPost}'.trim();
          citations.add({
            'index': idx,
            'bookKey': h.bookKey,
            'bookTitle': h.title,
            'chapter': h.chapter,
            'locator': h.locator,
            'excerpt': excerpt,
          });
          sysBuf.writeln('[$idx] 《${h.title}》· ${h.chapter}：$excerpt');
        }
      }
    }

    // Include book notes when scope is notes or whole_book
    if (bookKey.isNotEmpty &&
        (scope == 'notes' || scope == 'whole_book' || scope == 'read_so_far')) {
      final bookNotes = db.listNotes(bookKey: bookKey);
      if (bookNotes.isNotEmpty) {
        sysBuf.writeln('\n【本书读者笔记与想法】');
        for (final n in bookNotes.take(scope == 'notes' ? 20 : 6)) {
          final idx = citations.length + 1;
          final rec = n.record;
          final quote = rec.content.trim();
          final note = (rec.readerNote ?? '').trim();
          final combined = [
            if (quote.isNotEmpty) '摘录：$quote',
            if (note.isNotEmpty) '想法：$note',
          ].join(' | ');
          if (combined.isEmpty) continue;
          citations.add({
            'index': idx,
            'bookKey': bookKey,
            'bookTitle': bookRow?['title'] ?? '',
            'chapter': rec.chapter.isNotEmpty ? rec.chapter : '笔记',
            'locator': rec.cfi,
            'excerpt': combined.length > 220 ? '${combined.substring(0, 220)}…' : combined,
          });
          sysBuf.writeln('[$idx] $combined');
        }
      }
    }

    final systemPrompt = sysBuf.toString().trim();
    final sessionId = body['sessionId']?.toString().trim() ?? '';
    final sessionTitle = body['sessionTitle']?.toString().trim() ?? '';

    final controller = StreamController<List<int>>();

    void sendEvent(String eventName, Map<String, dynamic> data) {
      if (controller.isClosed) return;
      controller.add(utf8.encode('event: $eventName\ndata: ${jsonEncode(data)}\n\n'));
    }

    unawaited(() async {
      final fullReply = StringBuffer();
      try {
        sendEvent('citations', {'citations': citations});

        await _streamUpstream(
          provider: effectiveProvider,
          systemPrompt: systemPrompt,
          messages: rawMessages,
          onDelta: (chunk) {
            if (chunk.isEmpty) return;
            fullReply.write(chunk);
            sendEvent('delta', {'text': chunk});
          },
        );

        final finalText = fullReply.toString();

        // Optionally persist completed conversation turn atomically on server
        if (sessionId.isNotEmpty) {
          final existingRow = db.db.select(
            'SELECT payload_json FROM ai_sessions WHERE session_id = ? AND is_deleted = 0',
            [sessionId],
          );
          Map<String, dynamic> sessionPayload;
          if (existingRow.isNotEmpty) {
            sessionPayload = Map<String, dynamic>.from(
              jsonDecode(existingRow.first['payload_json'] as String) as Map,
            );
          } else {
            sessionPayload = {
              'id': sessionId,
              'bookKey': bookKey.isNotEmpty ? bookKey : null,
              'title': sessionTitle.isNotEmpty
                  ? sessionTitle
                  : (lastUserText.length > 28
                      ? '${lastUserText.substring(0, 28)}…'
                      : lastUserText),
              'pinned': false,
              'archived': false,
              'createdAtMs': DateTime.now().millisecondsSinceEpoch,
              'messages': <dynamic>[],
            };
          }
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          final persistedMsgs = List<dynamic>.from(
            (body['persistMessages'] as List?) ??
                [
                  ...rawMessages.map((m) => {
                        'id': 'm_${nowMs}_${m['role']}',
                        'role': m['role'],
                        'content': m['content'],
                        'timestampMs': nowMs,
                      }),
                ],
          );
          persistedMsgs.add({
            'id': 'm_${nowMs}_assistant',
            'role': 'assistant',
            'content': finalText,
            'citations': citations,
            'model': effectiveProvider['model'],
            'timestampMs': nowMs,
          });
          sessionPayload['messages'] = persistedMsgs;
          sessionPayload['updatedAtMs'] = nowMs;
          if (bookKey.isNotEmpty) sessionPayload['bookKey'] = bookKey;
          await _saveSessionInDb(
            sessionId: sessionId,
            payload: sessionPayload,
            sourceDevice: principal.deviceId,
          );
          await fts.syncMetadataIndex();
        }

        sendEvent('done', {
          'text': finalText,
          'citations': citations,
          'model': effectiveProvider['model'],
        });
      } catch (e) {
        sendEvent('error', {'message': e.toString()});
      } finally {
        await controller.close();
      }
    }());

    return Response.ok(
      controller.stream,
      headers: {
        'content-type': 'text/event-stream; charset=utf-8',
        'cache-control': 'no-cache, no-transform',
        'connection': 'keep-alive',
        'x-accel-buffering': 'no',
      },
      context: {'shelf.io.buffer_output': false},
    );
  }

  /// Summarizes earlier conversation turns into a compact context block.
  Future<Response> _compressContext(Request req) async {
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }
    final provider = configStore.resolveAiProvider(
      providerId: body['providerId']?.toString(),
    );
    if (provider == null ||
        (provider['baseUrl'] ?? '').toString().trim().isEmpty) {
      return jsonError(400, 'ai_not_configured', 'No AI provider configured.');
    }
    final messages = (body['messages'] as List? ?? const [])
        .whereType<Map>()
        .map((m) => '${m['role']}: ${m['content']}')
        .join('\n\n');
    if (messages.trim().isEmpty) {
      return jsonError(400, 'empty_messages', 'Nothing to compress.');
    }
    try {
      final summary = await _completeOnce(
        provider: provider,
        systemPrompt:
            '请将以下阅读对话压缩为一段结构化中文摘要（保留核心结论、关键书内引文与未解答问题，300 字以内）。',
        messages: [
          {'role': 'user', 'content': messages},
        ],
        maxTokens: 512,
      );
      return jsonOk({'ok': true, 'summary': summary.trim()});
    } catch (e) {
      return jsonError(502, 'ai_upstream_error', e.toString());
    }
  }

  Future<void> _streamUpstream({
    required Map<String, dynamic> provider,
    required String systemPrompt,
    required List<Map<String, String>> messages,
    required void Function(String chunk) onDelta,
  }) async {
    final protocol = (provider['protocol'] ?? 'openai').toString().toLowerCase();
    final baseUrl = (provider['baseUrl'] ?? '').toString().trim().replaceAll(RegExp(r'/+$'), '');
    final apiKey = (provider['apiKey'] ?? '').toString().trim();
    final model = (provider['model'] ?? 'gpt-4o-mini').toString().trim();
    final temperature = (provider['temperature'] as num?)?.toDouble() ?? 0.4;
    final maxTokens = (provider['maxTokens'] as num?)?.toInt() ?? 2048;

    if (protocol == 'anthropic') {
      final url = baseUrl.endsWith('/messages') ? baseUrl : '$baseUrl/messages';
      final req = http.Request('POST', Uri.parse(url));
      req.headers['content-type'] = 'application/json';
      req.headers['anthropic-version'] = '2023-06-01';
      if (apiKey.isNotEmpty) req.headers['x-api-key'] = apiKey;
      req.body = jsonEncode({
        'model': model,
        'max_tokens': maxTokens,
        'temperature': temperature,
        'system': systemPrompt,
        'stream': true,
        'messages': messages,
      });
      final resp = await _http.send(req).timeout(const Duration(seconds: 60));
      if (resp.statusCode >= 400) {
        final err = await resp.stream.bytesToString();
        throw Exception('Anthropic HTTP ${resp.statusCode}: $err');
      }
      await for (final line in resp.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
        if (!line.startsWith('data:')) continue;
        final payload = line.substring(5).trim();
        if (payload.isEmpty || payload == '[DONE]') continue;
        try {
          final obj = jsonDecode(payload) as Map<String, dynamic>;
          if (obj['type'] == 'content_block_delta') {
            final text = (obj['delta'] as Map?)?['text']?.toString() ?? '';
            if (text.isNotEmpty) onDelta(text);
          }
        } catch (_) {}
      }
      return;
    }

    if (protocol == 'gemini') {
      final url = baseUrl.contains(':streamGenerateContent')
          ? baseUrl
          : '$baseUrl/models/$model:streamGenerateContent?alt=sse${apiKey.isNotEmpty ? '&key=${Uri.encodeQueryComponent(apiKey)}' : ''}';
      final req = http.Request('POST', Uri.parse(url));
      req.headers['content-type'] = 'application/json';
      req.body = jsonEncode({
        'systemInstruction': {
          'parts': [
            {'text': systemPrompt},
          ],
        },
        'contents': messages
            .map((m) => {
                  'role': m['role'] == 'assistant' ? 'model' : 'user',
                  'parts': [
                    {'text': m['content']},
                  ],
                })
            .toList(),
        'generationConfig': {
          'temperature': temperature,
          'maxOutputTokens': maxTokens,
        },
      });
      final resp = await _http.send(req).timeout(const Duration(seconds: 60));
      if (resp.statusCode >= 400) {
        final err = await resp.stream.bytesToString();
        throw Exception('Gemini HTTP ${resp.statusCode}: $err');
      }
      await for (final line in resp.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
        if (!line.startsWith('data:')) continue;
        final payload = line.substring(5).trim();
        if (payload.isEmpty || payload == '[DONE]') continue;
        try {
          final obj = jsonDecode(payload) as Map<String, dynamic>;
          final candidates = obj['candidates'] as List?;
          final parts = ((candidates?.firstOrNull as Map?)?['content']
              as Map?)?['parts'] as List?;
          if (parts != null) {
            for (final p in parts) {
              final text = (p as Map?)?['text']?.toString() ?? '';
              if (text.isNotEmpty) onDelta(text);
            }
          }
        } catch (_) {}
      }
      return;
    }

    // Default: OpenAI-compatible `/chat/completions`
    final url = baseUrl.endsWith('/chat/completions')
        ? baseUrl
        : '$baseUrl/chat/completions';
    final req = http.Request('POST', Uri.parse(url));
    req.headers['content-type'] = 'application/json';
    if (apiKey.isNotEmpty) req.headers['authorization'] = 'Bearer $apiKey';
    req.body = jsonEncode({
      'model': model,
      'stream': true,
      'temperature': temperature,
      'max_tokens': maxTokens,
      'messages': [
        if (systemPrompt.isNotEmpty) {'role': 'system', 'content': systemPrompt},
        ...messages,
      ],
    });
    final resp = await _http.send(req).timeout(const Duration(seconds: 60));
    if (resp.statusCode >= 400) {
      final err = await resp.stream.bytesToString();
      throw Exception('OpenAI HTTP ${resp.statusCode}: $err');
    }

    final contentType = (resp.headers['content-type'] ?? '').toLowerCase();
    if (contentType.contains('application/json') &&
        !contentType.contains('text/event-stream')) {
      // Fallback if an OpenAI-compatible endpoint returns non-streaming JSON
      final raw = await resp.stream.bytesToString();
      final obj = jsonDecode(raw) as Map<String, dynamic>;
      final content = (((obj['choices'] as List?)?.firstOrNull as Map?)?['message']
          as Map?)?['content']?.toString() ??
          '';
      if (content.isNotEmpty) onDelta(content);
      return;
    }

    await for (final line in resp.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())) {
      if (!line.startsWith('data:')) continue;
      final payload = line.substring(5).trim();
      if (payload.isEmpty || payload == '[DONE]') continue;
      try {
        final obj = jsonDecode(payload) as Map<String, dynamic>;
        final choice = (obj['choices'] as List?)?.firstOrNull as Map?;
        final delta = choice?['delta'] as Map?;
        final text = delta?['content']?.toString() ??
            (choice?['message'] as Map?)?['content']?.toString() ??
            '';
        if (text.isNotEmpty) onDelta(text);
      } catch (_) {}
    }
  }

  Future<String> _completeOnce({
    required Map<String, dynamic> provider,
    required String systemPrompt,
    required List<Map<String, String>> messages,
    int maxTokens = 512,
  }) async {
    final buf = StringBuffer();
    await _streamUpstream(
      provider: {...provider, 'maxTokens': maxTokens},
      systemPrompt: systemPrompt,
      messages: messages,
      onDelta: buf.write,
    );
    return buf.toString();
  }
}
