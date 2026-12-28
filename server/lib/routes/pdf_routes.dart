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
import '../storage/pdf_tools.dart';
import 'api_helpers.dart';

class PdfRoutes {
  PdfRoutes(this.db, this.blobStore, this.configStore, this.events);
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
      if (_book(raw)?.record.fileMd5 != md5) return null;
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
    final edits = PdfCorrections.read(db, book.record.fileMd5);
    return jsonOk({'id': edits.id, 'items': edits.items});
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
    String? proofread, extract, transcription;
    var rapid = false;
    try {
      final body = await readJsonBody(request);
      if ((body['sha'] != null && sha != body['sha']) || changed())
        return stale();
      final box = body['area'];
      final name = body['engine'];
      if (name is! String ||
          !const ['rapid', 'vision', 'mineru'].contains(name)) {
        return jsonError(
            400, 'invalid_engine', '请选择 RapidOCR、AI 文字识别或 MinerU。');
      }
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
      proofread = body['proofread'] as String?;
      extract = body['extract'] as String?;
      if (extract != null &&
          (name != 'vision' ||
              box == null ||
              proofread != null ||
              !['text', 'formula'].contains(extract)))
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
    try {
      final lines = await PdfTools.recognize(path, page, area,
          localPpm: rapid ? _rapid.recognize : null,
          external: engine == null
              ? null
              : (png) async {
                  if (changed()) return [];
                  final confirmed =
                      PdfOcrEngine.read(configStore, engine!.name);
                  if (confirmed == null || confirmed.scope != engine.scope) {
                    throw const _ServiceChanged();
                  }
                  if (extract != null) {
                    transcription = await confirmed.extract(png,
                        formula: extract == 'formula');
                    return [];
                  }
                  return confirmed.recognize(png, proofread: proofread);
                });
      if (changed()) return stale();
      if (extract != null) return jsonOk({'text': transcription});
      return jsonOk({'lines': lines, if (area != null) 'partial': true});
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
      _recognizing = false;
    }
  }
}

class _ServiceChanged implements Exception {
  const _ServiceChanged();
}
