import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_sync_core/anx_sync_core.dart';
import '../services/cloud_services_config.dart';
import '../services/service_vault.dart';
import '../events/event_bus.dart';
import '../storage/pdf_ocr_engines.dart';
import '../storage/rapid_ocr.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../storage/blob_store.dart';
import '../storage/pdf_corrections.dart';
import '../storage/pdf_recognition.dart';
import '../storage/pdf_review.dart';
import '../storage/pdf_tools.dart';
import 'api_helpers.dart';

class PdfRoutes {
  PdfRoutes(
      this.db, this.blobStore, this.configStore, this.events, this.refreshPdf);
  final void Function(String) refreshPdf;
  final _pendingRefresh = <String, Timer>{};

  void _refresh(String key, {bool later = false}) {
    _pendingRefresh.remove(key)?.cancel();
    if (!later) return refreshPdf(key);
    // Unmounting the reader after a page should also flush a partial job.
    _pendingRefresh[key] =
        Timer(const Duration(seconds: 3), () => _refresh(key));
  }

  final CloudServicesConfigStore configStore;
  final CloudEventBus events;
  final CloudDatabase db;
  final BlobStore blobStore;
  bool _recognizing = false;
  late final _rapid = RapidOcr(blobStore.dataDir);
  bool _updatingModel = false;
  Future<Map<String, dynamic>>? _checking;

  Router get router => Router()
    ..get('/api/pdf/engines', _engines)
    ..get('/api/pdf/rapid', _modelStatus)
    ..post('/api/pdf/rapid', _updateModel)
    ..delete('/api/pdf/rapid', _updateModel)
    ..post('/api/pdf/<bookKey>/resolve/<page>', _resolve)
    ..get('/api/pdf/<bookKey>/corrections', _corrections)
    ..get('/api/pdf/<bookKey>/review', _review)
    ..post('/api/pdf/<bookKey>/review', _review)
    ..put('/api/pdf/<bookKey>/review/<page>', _review)
    ..delete('/api/pdf/<bookKey>/review/<page>', _review)
    ..get('/api/pdf/recognition',
        (Request request) => jsonOk({'books': PdfRecognition.inventory(db)}))
    ..get('/api/pdf/<bookKey>/recognition/<page>', _readRecognition)
    ..put('/api/pdf/<bookKey>/recognition', _changeRecognition)
    ..delete('/api/pdf/<bookKey>/recognition', _changeRecognition)
    ..get('/api/pdf/<bookKey>/block/<index>', _block)
    ..get('/api/pdf/<bookKey>/thumbnail/<page>', _thumbnail)
    ..post('/api/pdf/<bookKey>/ocr/<page>', _ocr);

  Future<Response> _engines(Request request) async {
    final engines = <Map<String, String>>[];
    if (await _rapid.installed) {
      final status = await _rapidStatus();
      if (status['valid'] == true && status['available'] == true) {
        engines.add(RapidOcr.description);
      }
    }
    try {
      for (final name in ['vision', 'mineru']) {
        final engine = PdfOcrEngine.read(configStore, name);
        if (engine != null) engines.add(engine.description);
      }
    } on ServiceKeyUnavailable {
      // Local models do not depend on third-party service credentials.
      return jsonOk({'engines': engines, 'locked': true});
    }
    return jsonOk({'engines': engines});
  }

  Future<Map<String, dynamic>> _rapidStatus() =>
      _checking ??= _rapid.status().whenComplete(() => _checking = null);

  Future<Response> _modelStatus(Request request) async =>
      jsonOk(await _rapidStatus());

  Future<Response> _updateModel(Request request) async {
    if ((await readJsonBody(request))['confirm'] != true) {
      return jsonError(400, 'confirmation_required', '请确认对本云库模型的操作。');
    }
    if (_recognizing || _updatingModel) {
      return jsonError(429, 'ocr_busy', '正在识别或更新模型，请稍后重试。');
    }
    _updatingModel = true;
    try {
      if (request.method == 'DELETE') {
        await _rapid.remove();
      } else {
        await _rapid.install();
      }
      _checking = null;
      return jsonOk({'ok': true});
    } on Object {
      return jsonError(422, 'model_failed', '模型操作未完成，请检查云库的网络、存储和 ONNX 运行环境。');
    } finally {
      _updatingModel = false;
    }
  }

  Future<Response> _resolve(Request request, String raw, String number) async {
    final principal = requirePrincipal(request);
    final body = await readJsonBody(request);
    final md5 = _book(raw)?.record.fileMd5;
    final page = int.tryParse(number);
    if (md5 == null || md5.isEmpty || page == null || page < 1 || page > 999999)
      return jsonError(404, 'missing_page', '无法找到此页。');
    final key = '${PdfCorrections.bookId(md5)}/$page';
    String? data;
    if (body['delete'] != true) {
      try {
        data =
            ReadingRecord.fromWeb('corrections', key, jsonEncode(body['data']));
      } on FormatException {
        throw const InvalidReadingRecord();
      }
    }
    final seq = await db.writeTxn(() {
      final current = _book(raw);
      if (current?.record.fileMd5 != md5 ||
          body['sha'] != null && body['sha'] != current?.fileSha256) {
        return null;
      }
      final rows = db.db.select(
          "SELECT payload_json FROM reading_data_items WHERE kind='corrections' AND item_key=?",
          [key]);
      if (rows.isEmpty) return null;
      final versions = ThoughtVersions.fromJson(
          jsonDecode(rows.single['payload_json'] as String) as Map);
      if (!versions.pending ||
          PdfCorrections.version(versions) != body['revision']) return null;
      final next =
          versions.write(db.nextServerHlc(nodeId: principal.deviceId), data);
      return db.putReadingDataRecordsInTxn(
          kind: 'corrections',
          incomingRecords: {key: next.toJson()},
          sourceDevice: principal.deviceId);
    });
    if (seq == null) return jsonError(409, 'changed_item', '校正已有新版本，请重新核对。');
    events.publish(CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {
            'type': 'reading_data.updated',
            'kind': 'corrections',
            'itemKey': key
          }
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch));
    _refresh(decodePathParam(raw));
    return jsonOk({'ok': true, 'seq': seq});
  }

  CloudBookRow? _book(String raw) {
    final book = db.getBook(decodePathParam(raw));
    if (book == null || book.record.isDeleted || book.format != 'pdf')
      return null;
    return book;
  }

  Response _corrections(Request request, String raw) {
    final book = _book(raw);
    if (book == null || (book.record.fileMd5 ?? '').isEmpty) {
      return jsonError(404, 'missing_pdf', '未找到 PDF 或文件指纹。');
    }
    final sha = book.fileSha256;
    final requested = request.url.queryParameters['sha'];
    if (requested != null && requested != sha) return _changedRecognition();
    final edits = PdfCorrections.read(db, book.record.fileMd5);
    return jsonOk({
      'id': edits.id,
      'items': edits.items,
      if (sha != null)
        'recognition': PdfRecognition(db, book.record.bookKey, sha).manifest(),
    });
  }

  Future<Response> _review(Request req, String raw, [String? number]) async {
    final store = PdfRecognition(
        db, decodePathParam(raw), req.url.queryParameters['sha'] ?? '');
    if (!store.current) return _changedRecognition();
    final work = PdfReview(store);
    final owner = requirePrincipal(req);
    if (req.method == 'GET') return jsonOk({'items': work.pages()});
    try {
      final body = await readJsonBody(req, maxBytes: 4 << 20);
      final result = await db.writeTxn(() {
        if (number == null) {
          if (body['action'] is! String || body['pages'] is! List)
            throw const FormatException();
          return work.batch(
              body['action'] as String, body['pages'] as List, owner.deviceId);
        }
        final page = PdfReview.number(int.tryParse(number));
        if (req.method == 'DELETE') {
          if (body['confirm'] != true) throw const FormatException();
          work.discard(page, body['revision']);
          return <String, dynamic>{'ok': true};
        }
        return work.draft(page, body);
      });
      if (result['seq'] != null) {
        _refresh(store.key);
        events.publish(CloudSyncEvent(
          seq: result['seq'] as int,
          sourceDevice: owner.deviceId,
          sourceName: owner.deviceName,
          changes: [
            {
              'type': 'reading_data.updated',
              'kind': 'corrections',
              'bookKey': store.key
            }
          ],
          timestampMs: DateTime.now().millisecondsSinceEpoch,
        ));
      }
      return jsonOk(result);
    } on OcrChanged {
      return jsonError(409, 'changed_review', '原件、文字或草稿已更新，请核对云端版本。');
    } on FormatException {
      return jsonError(400, 'invalid_review', '请核对页码、行号和校正内容。');
    }
  }

  /// Persist the claim before dispatch. A response lost on the last hop can
  /// be read back without billing the page again. Interrupted attempts stay
  /// visible and require separate confirmation to retry.
  Future<Response> _proof(PdfRecognition store, String path, int page,
      PdfOcrEngine engine, Map body) async {
    final review = PdfReview(store);
    Map<String, dynamic>? claim;
    var finished = false;
    try {
      final item = await db.writeTxn(() => review.begin(page, body));
      claim = item;
      final lines = (item['base'] as String).split('\n');
      final indices = [
        for (var i = 0; i < lines.length; i++)
          if (lines[i].trim().isNotEmpty) i
      ];
      late List<Map<String, dynamic>> suggestions;
      await PdfTools.recognize(path, page, null, external: (png) async {
        review.confirm(page, item);
        if (_visionOff) throw const _SceneOff();
        final configured = PdfOcrEngine.read(configStore, 'vision');
        if (configured == null || configured.scope != engine.scope)
          throw const _ServiceChanged();
        suggestions = await configured
            .proofPage(png, [for (final i in indices) lines[i]]);
        for (final change in suggestions) {
          change['line'] = indices[change['line'] as int];
        }
        return [];
      });
      final result =
          await db.writeTxn(() => review.complete(page, item, suggestions));
      finished = true;
      return jsonOk(result);
    } on FormatException {
      return jsonError(422, 'unverified_page', '本页未能可靠核对，可能漏行或错位。请查看原页。');
    } finally {
      final started = claim;
      if (!finished && started != null) {
        try {
          await db.writeTxn(() => review.complete(page, started, null));
        } on OcrChanged {
          // A replacement or an explicit discard invalidated this claim.
        }
      }
    }
  }

  Response _changedRecognition() =>
      jsonError(409, 'changed_recognition', '原件、识别任务或识别结果已更新，请刷新核对。');

  Response _readRecognition(Request req, String raw, String number) {
    final query = req.url.queryParameters;
    final page = int.tryParse(number);
    final store = PdfRecognition(db, decodePathParam(raw), query['sha'] ?? '');
    if (page == null ||
        page < 1 ||
        page > 999999 ||
        !store.current ||
        query['revision'] == null) return _changedRecognition();
    final data = store.read(page, revision: query['revision']);
    return data == null ? _changedRecognition() : jsonOk(data);
  }

  Future<Response> _changeRecognition(Request req, String raw) async {
    final store = PdfRecognition(
        db, decodePathParam(raw), req.url.queryParameters['sha'] ?? '');
    if (!store.current) return _changedRecognition();
    try {
      final body = await readJsonBody(req, maxBytes: 8 << 20);
      final revision = body['revision'];
      if (revision is! String || revision.length > 64)
        throw const FormatException();
      if (_activeOcrBook == store.key) {
        return jsonError(429, 'ocr_busy', '本书正在识别，请等待当前页面完成。');
      }
      final result = await db.writeTxn(() {
        if (req.method == 'DELETE') {
          final page = body['page'];
          if (body['confirm'] != true ||
              (page != null && (page is! int || page < 1 || page > 999999))) {
            throw const FormatException();
          }
          return store.clear(revision, page as int?);
        }
        if (body.containsKey('preferOcr')) {
          if (body['preferOcr'] is! bool || body.length != 2)
            throw const FormatException();
          return store.preference(revision, body['preferOcr'] as bool);
        }
        if (!body.containsKey('job')) throw const FormatException();
        final job = body['job'];
        return store.plan(
            revision, job == null ? null : PdfRecognition.validateJob(job));
      });
      if (body['job'] == null || (body['job'] as Map)['failed'] == true) {
        _refresh(store.key);
      }
      _emitRecognition(req, store.key);
      return jsonOk(result);
    } on OcrChanged {
      return _changedRecognition();
    } on OcrDraftProtected {
      return jsonError(409, 'protected_review', '有校对草稿或待处理建议，请先保存或放弃相应页面。');
    } on FormatException {
      return jsonError(400, 'invalid_recognition', '请核对识别范围和原件。');
    }
  }

  String? _activeOcrBook;

  void _emitRecognition(Request request, String key) {
    final principal = requirePrincipal(request);
    events.publish(CloudSyncEvent(
      seq: db.latestSeq,
      sourceDevice: principal.deviceId,
      sourceName: principal.deviceName,
      changes: [
        {'type': 'pdf.ocr', 'bookKey': key}
      ],
      timestampMs: DateTime.now().millisecondsSinceEpoch,
    ));
  }

  String? _path(String raw) {
    final sha = _book(raw)?.fileSha256;
    final blob = sha == null ? null : db.getBlobBySha256(sha);
    if (blob == null) return null;
    return blobStore.absolutePath(blob['rel_path'] as String);
  }

  // A 206 response can be evicted or combined with a cancelled full GET.
  // Expose each requested 64 KiB block as a complete, versioned resource.
  Future<Response> _block(Request req, String raw, String number) async {
    const size = 64 * 1024;
    final book = _book(raw);
    final sha = book?.fileSha256;
    final length = book?.fileSizeBytes;
    if (sha == null || length == null) {
      return jsonError(404, 'missing_pdf', '未找到 PDF 原件。');
    }
    if (req.url.queryParameters['v'] != sha) {
      return jsonError(409, 'source_changed', '原件已更新，请重新打开。');
    }
    final index = int.tryParse(number);
    if (index == null || index < 0 || index >= (length + size - 1) ~/ size) {
      return jsonError(416, 'invalid_block', '无效的 PDF 文件块。');
    }
    final path = _path(raw);
    if (path == null || (await File(path).stat()).size != length) {
      return jsonError(404, 'missing_pdf', 'PDF 原件不完整。');
    }
    final start = index * size;
    final end = (start + size).clamp(0, length);
    final headers = {
      'etag': '"$sha-$start-$end"',
      'cache-control': browserFileCache(req),
    };
    if (req.headers['if-none-match'] == headers['etag']) {
      return Response.notModified(headers: headers);
    }
    return Response.ok(File(path).openRead(start, end), headers: {
      ...headers,
      'content-type': 'application/octet-stream',
      'content-length': '${end - start}',
    });
  }

  Future<Response> _thumbnail(
      Request request, String raw, String number) async {
    final path = _path(raw), page = int.tryParse(number);
    if (path == null || page == null || page < 1 || page > 999999) {
      return jsonError(404, 'missing_page', '无法找到此页。');
    }
    final sha = request.url.queryParameters['sha'] ?? _book(raw)?.fileSha256;
    bool changed() => sha == null || _book(raw)?.fileSha256 != sha;
    Response stale() => jsonError(409, 'source_changed', '原件已更新，请重新选择。');
    if (changed()) return stale();
    final headers = {
      'etag': '"$sha-p$page-preview768-v1"',
      'cache-control': browserFileCache(request),
    };
    if (request.headers['if-none-match'] == headers['etag'] &&
        await File(path).exists()) {
      return Response.notModified(headers: headers);
    }
    try {
      final image = await PdfTools.thumbnail(path, page);
      if (changed()) return stale();
      return Response.ok(image, headers: {
        ...headers,
        'content-type': 'image/jpeg',
      });
    } on PdfBusy {
      return jsonError(429, 'pdf_busy', '正在处理其他页面，请稍后重试。');
    } on Exception {
      return jsonError(422, 'pdf_render_failed', '此页暂时无法预览。');
    }
  }

  bool get _visionOff => db.db
      .select("SELECT 1 FROM web_state WHERE state_key='ai-scene-off-v1.ocr'")
      .isNotEmpty;

  Response _sceneOff() =>
      jsonError(403, 'scene_disabled', '当前云库已关闭 AI 文字识别与校对。');

  Future<Response> _ocr(Request request, String raw, String number) async {
    final path = _path(raw), page = int.tryParse(number);
    if (path == null || page == null || page < 1 || page > 999999) {
      return jsonError(404, 'missing_page', '无法找到此页。');
    }
    List<double>? area;
    PdfOcrEngine? engine;
    final sha = _book(raw)?.fileSha256;
    bool changed() => _book(raw)?.fileSha256 != sha;
    Response stale() => jsonError(409, 'source_changed', '原件已更新，请先刷新并重新选择。');
    Response serviceChanged() =>
        jsonError(409, 'changed_service', '识别服务已变更，请重新确认。');
    String? proofread, extract, transcription, revision;
    Map? proof;
    final store = PdfRecognition(db, decodePathParam(raw), sha ?? '');
    late String requestedEngine, requestedScope;
    var rapid = false;
    try {
      final body = await readJsonBody(request, maxBytes: 4 << 20);
      if ((body['sha'] != null && sha != body['sha']) || changed())
        return stale();
      final box = body['area'];
      final name = body['engine'];
      if (name is! String ||
          !const ['rapid', 'vision', 'mineru'].contains(name)) {
        return jsonError(
            400, 'invalid_engine', '请选择 RapidOCR、AI 文字识别或 MinerU。');
      }
      if (name == 'vision' && _visionOff) return _sceneOff();
      rapid = name == 'rapid';
      if (rapid) {
        if (body['scope'] != RapidOcr.description['scope'] ||
            !await _rapid.verified()) {
          return serviceChanged();
        }
      } else {
        engine = PdfOcrEngine.read(configStore, name);
        if (engine == null || body['scope'] != engine.scope) {
          return serviceChanged();
        }
      }
      requestedEngine = name;
      requestedScope = body['scope'] as String;
      revision = body['revision'] as String?;
      if (revision != null &&
          (body['sha'] != sha ||
              body['proofread'] != null ||
              body['extract'] != null ||
              revision.isEmpty)) throw const FormatException();
      proof = body['proofPage'] as Map?;
      if (proof != null &&
          (body['sha'] != sha ||
              revision != null ||
              name != 'vision' ||
              box != null ||
              body['extract'] != null ||
              body['proofread'] != null)) throw const FormatException();
      proofread = body['proofread'] as String?;
      extract = body['extract'] as String?;
      if (extract != null &&
          (name != 'vision' ||
              box == null ||
              proofread != null ||
              !['text', 'formula', 'table'].contains(extract)))
        throw const FormatException();
      if (proofread != null &&
          (name != 'vision' ||
              box == null ||
              proofread.trim().isEmpty ||
              proofread.length > 8192 ||
              proofread.contains(RegExp(r'[\r\n]'))))
        throw const FormatException();
      if (box != null) {
        area = (box as List).map((v) => (v as num).toDouble()).toList();
        if (area.length != 4 ||
            area.any((v) => !v.isFinite || v < 0 || v > 1) ||
            area[0] >= area[2] ||
            area[1] >= area[3]) {
          throw const FormatException();
        }
      }
    } on Object {
      return jsonError(400, 'invalid_area', '请重新选择识别区域。');
    }
    if (_recognizing || (rapid && _updatingModel))
      return jsonError(429, 'ocr_busy', '正在识别或更新模型，请稍后重试。');
    _recognizing = true;
    _activeOcrBook = store.key;
    var committed = false;
    Future<Response> finish(List<Map<String, dynamic>> lines) async {
      try {
        final result =
            await db.writeTxn(() => store.finish(revision!, page, lines, area));
        committed = true;
        _refresh(store.key, later: (result['work'] as Map)['job'] != null);
        _emitRecognition(request, store.key);
        return jsonOk(result);
      } on OcrChanged {
        rethrow;
      } on Object {
        return jsonError(503, 'ocr_not_saved', '识别结果未确认保存，请先核对云库和任务记录。');
      }
    }

    try {
      if (proof != null) return await _proof(store, path, page, engine!, proof);
      if (revision != null) {
        final job = store.checkPage(
            revision, page, requestedEngine, requestedScope, area);
        if (store.skipPage(page, job)) return await finish([]);
        _pendingRefresh.remove(store.key)?.cancel();
      }
      final rapidThreads = rapid ? configStore.rapidOcrThreads : 1;
      final lines = await PdfTools.recognize(path, page, area,
          localPpm: rapid
              ? (ppm) => _rapid.recognize(ppm, threads: rapidThreads)
              : null,
          external: engine == null
              ? null
              : (png) async {
                  if (changed()) return [];
                  if (revision != null) {
                    final job = store.checkPage(
                        revision, page, requestedEngine, requestedScope, area);
                    if (store.skipPage(page, job)) return [];
                  }
                  if (requestedEngine == 'vision' && _visionOff)
                    throw const _SceneOff();
                  final confirmed =
                      PdfOcrEngine.read(configStore, engine!.name);
                  if (confirmed == null || confirmed.scope != engine.scope) {
                    throw const _ServiceChanged();
                  }
                  if (extract != null) {
                    transcription = await confirmed.extract(png,
                        formula: extract == 'formula',
                        table: extract == 'table');
                    return [];
                  }
                  return confirmed.recognize(png, proofread: proofread);
                });
      if (changed()) return stale();
      if (extract != null) return jsonOk({'text': transcription});
      if (revision != null) return await finish(lines);
      return jsonOk({'lines': lines, if (area != null) 'partial': true});
    } on OcrChanged {
      return _changedRecognition();
    } on _SceneOff {
      return _sceneOff();
    } on _ServiceChanged {
      return serviceChanged();
    } on ServicesChanged {
      return serviceChanged();
    } on ServiceKeyUnavailable {
      return serviceChanged();
    } on PdfBusy {
      return jsonError(429, 'pdf_busy', '正在处理其他页面，请稍后重试。');
    } on Object {
      if (rapid)
        return jsonError(422, 'ocr_failed', 'RapidOCR 未完成，请核对云库模型、运行环境和页码。');
      return jsonError(422, 'ocr_failed', '未完成识别，请核对服务配置、图像支持和页面范围。');
    } finally {
      if (revision != null && !committed) _refresh(store.key);
      _recognizing = false;
      _activeOcrBook = null;
    }
  }
}

class _SceneOff implements Exception {
  const _SceneOff();
}

class _ServiceChanged implements Exception {
  const _ServiceChanged();
}
