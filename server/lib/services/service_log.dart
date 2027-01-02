import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';

import '../db/cloud_database.dart';
import 'ai_failure.dart';

part 'log_store.dart';

enum LogCategory {
  service,
  library,
  reading,
  search,
  model,
  tool,
  chat,
  ocr,
  translate,
  tts,
  sync,
  settings,
  backup,
}

enum LogLevel {
  debug,
  info,
  warning,
  error,
  off;

  String get label => name.toUpperCase();
}

enum LogOperation {
  chat('AI 会话'),
  modelHeaders('主模型返回响应头'),
  lookup('联网搜索'),
  searchHeaders('搜索服务返回响应头'),
  calculator('计算器'),
  bookSearch('书内搜索'),
  notesSearch('检索笔记'),
  compact('压缩上下文'),
  maintenance('会话后台任务'),
  scheduleIndex('定时索引'),
  scheduleBackup('定时备份'),
  backup('备份数据库'),
  editBackups('调整定时备份'),
  deleteBackup('删除备份'),
  editIndex('调整定时索引'),
  scan('扫描导入目录'),
  editBook('更新书籍信息'),
  deleteBook('删除书籍'),
  cabinets('管理书架'),
  tags('管理标签'),
  groups('管理分组'),
  testModel('测试模型'),
  testSearch('测试联网搜索'),
  search('检索书库'),
  reindex('建立关键词索引'),
  semantic('管理语义索引'),
  books('加载书架'),
  book('读取书籍信息'),
  opened('打开书籍'),
  importBooks('导入书籍'),
  trash('移入回收站'),
  restore('还原书籍'),
  notes('管理笔记'),
  ocr('识别 PDF 文字'),
  translate('翻译正文'),
  explain('解释选文'),
  speak('合成语音'),
  settings('管理服务配置'),
  read('读取'),
  create('提交'),
  update('更新'),
  remove('删除');

  const LogOperation(this.title);
  final String title;
}

const _messages = {
  'settings_changed': '模型配置或授权已变化，本次操作已停止。',
  'settings_search_changed': '检索权限已变化，请重新核对本轮工具。',
  'settings_memory_changed': '记忆或授权已变化，本次操作已停止。',
  'session_changed': '会话或检索设置已变化，未覆盖原记录。',
  'session_thought_changed': '想法已变动，未插入过时回复。',
  'no_ai_provider': '请先配置可用的模型。',
  'bad_probe': '请检查接口地址、密钥和测试设置。',
  'not_found': '没有找到请求的接口或资源。',
  'book_not_found': '没有找到书籍，请刷新书架。',
  'book_changed': '书籍信息已变化，请刷新后重试。',
  'source_changed': '原件或索引已更新，请重新打开。',
  'invalid_book': '请检查书籍格式和书籍信息。',
  'different_edition': '文件属于其他版本，请核对后重新选择。',
  'blob_not_found': '未找到云端原件或封面文件。',
  'upload_write_failed': '文件写入失败，请检查剩余空间和写入权限。',
  'upload_interrupted': '上传中断，请检查网络和原始文件。',
  'invalid_search': '检索范围、翻页位置或索引选项无效。',
  'search_busy': '已有检索正在进行。',
  'search_cancelled': '本次检索已取消。',
  'semantic_changed': '语义模型或索引状态已变化，请刷新后重试。',
  'scene_disabled': '当前云库已关闭该场景的 AI 功能。',
  'services_changed': '云端服务配置已变化，请重新确认。',
  'pdf_busy': '正在处理其他 PDF 页面，请稍后重试。',
  'ocr_busy': '正在识别或更新模型，请稍后重试。',
  'ocr_failed': '识别未完成，请检查模型、图像支持和页面范围。',
  'ocr_not_saved': '识别结果未确认保存，请先核对云库和任务记录。',
  'missing_pdf': '未找到完整的 PDF 原件。',
  'missing_page': '无法找到此页，请核对页码。',
  'translate_unconfigured': '请先配置翻译与解释场景的模型。',
  'translate_upstream_error': '翻译服务未返回可用的译文。',
  'explain_upstream_error': '解释服务未返回可用的解释。',
  'tts_upstream_error': '未取得音频，请检查朗读服务配置或网络。',
  'invalid_speech': '请检查音色、语速和音频格式。',
  'index_busy': '有索引任务正在运行。',
  'index_partial': '部分书籍未能建立完整索引，请检查原件和文字层。',
  'index_model': '语义模型不可用，请检查模型文件和当前选择。',
  'index_paused': '索引已中断或暂停。',
  'backup_busy': '有备份正在进行。',
  'backup_failed': '备份操作失败，请检查磁盘容量和写入权限。',
  'backup_retry': '定时备份失败，已安排重试。请检查磁盘容量和写入权限。',
};

String? _description(Object? code) =>
    _messages[code] ?? AiFailure.description(code);

/// Separate from the library, its backups and sync feed. Only generated trace
/// IDs, fixed operations and known diagnostics may cross this boundary.
class ServiceLog {
  ServiceLog(CloudDatabase library, {this.echo = false})
      : _store = _LogStore(library.dbPath, library.generation);

  static const pageSize = 300;
  final _LogStore _store;
  final bool echo;
  static final _categories = LogCategory.values.map((c) => c.name).toSet();
  static const _states = {'ok', 'cancelled', 'error'};
  static final _operations = {
    for (final op in LogOperation.values) op.name: op.title
  };
  static final _tracePattern = RegExp(r'^AI-[a-f0-9]{16}$');
  static final _traceKey = Object();

  void close() => _store.close();
  Future<void> clear() => _store.clear();
  void configure({LogLevel? level, int? capacity}) =>
      _store.configure(level: level, capacity: capacity);

  Map<String, Object> snapshot({String? before, String? trace, String? since}) {
    if (trace != null && !_tracePattern.hasMatch(trace))
      throw const FormatException();
    return _store.snapshot(before: before, trace: trace, since: since);
  }

  static Map<String, Object?> _entry(Row row) {
    final level = row['severity'];
    final trace = row['trace'];
    final code = row['code'];
    final message = _description(code);
    final reason = message ??
        (row['status'] != 'error'
            ? null
            : switch (row['http_status']) {
                400 => '请求参数无效，请检查设置或重新选择。',
                401 => '登录状态或服务凭据无效。',
                403 => '当前操作没有获得授权。',
                404 => '未找到请求的资源。',
                409 => '当前内容或设置已变化，请刷新后重试。',
                413 => '提交内容超过服务允许的大小。',
                429 => '请求过于频繁，请稍后再试。',
                500 => '云库处理请求时发生内部错误。',
                502 || 503 || 504 => '服务暂时不可用，请检查上游服务和网络。',
                507 => '云库可用空间不足。',
                _ => null
              });
    return {
      'id': row['id'],
      'atMs': row['at_ms'],
      'level': level is int && level >= 0 && level <= 3
          ? LogLevel.values[level].label
          : 'ERROR',
      'category':
          _categories.contains(row['category']) ? row['category'] : 'service',
      'status': _states.contains(row['status']) ? row['status'] : 'error',
      'durationMs': row['duration_ms'],
      if (_operations[row['operation']] case final title?) 'operation': title,
      if (trace is String && _tracePattern.hasMatch(trace)) 'trace': trace,
      if (row['related'] == 1) 'related': true,
      if (row['http_status'] != null) 'httpStatus': row['http_status'],
      if (code != null) 'code': message == null ? 'failed' : code,
      if (reason != null) 'message': reason,
    };
  }

  void record(LogCategory category,
      {required int durationMs,
      LogOperation? operation,
      LogLevel? level,
      String? code,
      int? httpStatus,
      bool cancelled = false}) {
    if (_store.closed) return;
    final known = _description(code) != null ? code : null;
    final failed = code != null || (httpStatus ?? 0) >= 400;
    final status = cancelled
        ? 'cancelled'
        : failed
            ? 'error'
            : 'ok';
    final severity = level ??
        (cancelled
            ? LogLevel.warning
            : failed
                ? LogLevel.error
                : LogLevel.info);
    if (severity == LogLevel.off) return;
    // A probe may return 424 even when the upstream rejected it with 404.
    final upstream = known == null ? null : int.tryParse(known.split('_').last);
    final http = upstream ?? httpStatus;
    try {
      final inserted = _store.append([
        DateTime.now().millisecondsSinceEpoch,
        category.name,
        status,
        durationMs,
        http != null && http >= 100 && http <= 599 ? http : null,
        known ?? (code != null ? 'failed' : null),
        severity.index,
        operation?.name,
        Zone.current[_traceKey],
      ]);
      if (echo && inserted) {
        stdout.writeln(
            '${severity.label} ${category.name} $status ${durationMs}ms');
      }
    } on LogChanged {
      // A late background task must not recreate a replaced library’s history.
    } on SqliteException {
      // Unavailable diagnostic storage must not break reading or AI jobs.
    } on IOException {
      // The optional console may also have been closed.
    }
  }

  Future<Response> observe(Request req, Handler handler) async {
    final path = req.url.path;
    if (path == 'api/admin/logs' || path == 'api/events') return handler(req);
    if (path == 'api/ai/chat/stream') {
      // The stream and its deferred jobs may outlive the browser. Do not copy
      // any browser-supplied request, session or device ID to the journal.
      final trace = const Uuid().v4().replaceAll('-', '').substring(0, 16);
      return runZoned(() => _observe(req, handler),
          zoneValues: {_traceKey: 'AI-$trace'});
    }
    return _observe(req, handler);
  }

  Future<Response> _observe(Request req, Handler handler) async {
    final path = req.url.path;
    final watch = Stopwatch()..start();
    final Response response;
    try {
      response = await handler(req);
    } catch (_) {
      record(_category(path),
          operation: _operation(req),
          durationMs: watch.elapsedMilliseconds,
          httpStatus: 500);
      rethrow;
    }
    // Suppress background polling, file chunks and progress ticks. The SSE
    // handshake is not a successful reply: the producer records completion.
    final read = req.method == 'GET' || req.method == 'HEAD';
    if (response.statusCode >= 400 ||
        path == 'api/books' ||
        path == 'api/search' ||
        (read &&
            (path == 'api/notes' ||
                RegExp(r'^api/books/[^/]+$').hasMatch(path))) ||
        (!read &&
            !const {'api/web/state', 'api/ai/chat/stream', 'api/ai/turns/read'}
                .contains(path) &&
            !path.endsWith('/reading-time') &&
            !path.endsWith('/progress') &&
            (!path.startsWith('api/uploads/') ||
                path.endsWith('/commit') ||
                path.endsWith('/confirm')))) {
      final code = response.context['anx.errorCode'];
      final upstream = response.context['anx.upstreamStatus'];
      record(_category(path),
          operation: _operation(req),
          level: response.statusCode < 400 &&
                  read &&
                  path != 'api/books' &&
                  path != 'api/search'
              ? LogLevel.debug
              : null,
          durationMs: watch.elapsedMilliseconds,
          httpStatus: upstream is int ? upstream : response.statusCode,
          cancelled: code == 'search_cancelled',
          code: code is String ? code : null);
    }
    return response;
  }

  static LogOperation _operation(Request req) =>
      switch (req.url.path.split('/')) {
        ['api', 'books'] => LogOperation.books,
        ['api', 'books', 'trash'] => LogOperation.trash,
        ['api', 'books', _, 'restore'] => LogOperation.restore,
        ['api', 'books', _, 'opened'] => LogOperation.opened,
        ['api', 'books', 'import'] ||
        ['api', 'import', 'selected'] ||
        ['api', 'uploads', _, 'commit' || 'confirm'] =>
          LogOperation.importBooks,
        ['api', 'import', 'scan'] => LogOperation.scan,
        ['api', 'books', _] when req.method == 'GET' => LogOperation.book,
        ['api', 'books', _] when req.method == 'PATCH' => LogOperation.editBook,
        ['api', 'books', _] when req.method == 'DELETE' =>
          LogOperation.deleteBook,
        ['api', 'cabinets'] => LogOperation.cabinets,
        ['api', 'tags', ...] => LogOperation.tags,
        ['api', 'groups', ...] => LogOperation.groups,
        ['api', 'notes', ...] ||
        ['api', 'books', _, 'notes', ...] =>
          LogOperation.notes,
        ['api', 'services', 'test-ai'] => LogOperation.testModel,
        ['api', 'services', 'test-search'] => LogOperation.testSearch,
        ['api', 'services', 'config', ...] => LogOperation.settings,
        ['api', 'admin', 'backup'] => LogOperation.backup,
        ['api', 'admin', 'backups', 'schedule'] => LogOperation.editBackups,
        ['api', 'admin', 'backups', _] when req.method == 'DELETE' =>
          LogOperation.deleteBackup,
        ['api', 'search', 'schedule'] => LogOperation.editIndex,
        ['api', 'search'] => LogOperation.search,
        ['api', 'search', 'reindex'] => LogOperation.reindex,
        ['api', 'search', 'semantic', ...] => LogOperation.semantic,
        ['api', 'pdf', _, 'ocr', _] => LogOperation.ocr,
        ['api', 'translate'] => LogOperation.translate,
        ['api', 'translate', 'explain'] => LogOperation.explain,
        ['api', 'tts', 'synthesize'] => LogOperation.speak,
        ['api', 'ai', 'chat', 'stream'] => LogOperation.chat,
        ['api', 'ai', 'compress'] => LogOperation.compact,
        _ => switch (req.method) {
            'GET' || 'HEAD' => LogOperation.read,
            'DELETE' => LogOperation.remove,
            'PATCH' || 'PUT' => LogOperation.update,
            _ => LogOperation.create
          }
      };

  static LogCategory _category(String path) => switch (path.split('/')) {
        ['api', 'services', 'test-search' || 'search'] ||
        ['api', 'search', ...] =>
          LogCategory.search,
        ['api', 'services', 'test-ai' || 'model', ...] => LogCategory.model,
        ['api', 'services', 'mineru', ...] ||
        ['api', 'pdf', ...] =>
          LogCategory.ocr,
        ['api', 'translate', ...] => LogCategory.translate,
        ['api', 'tts', ...] => LogCategory.tts,
        ['api', 'ai', ...] => LogCategory.chat,
        ['api', 'sync' || 'blobs', ...] => LogCategory.sync,
        ['api', 'admin', 'backup' || 'backups', ...] => LogCategory.backup,
        ['api', 'preferences' || 'services' || 'devices' || 'web', ...] =>
          LogCategory.settings,
        [
          'api',
          'books',
          _,
          'opened' || 'progress' || 'reading-time' || 'notes',
          ...
        ] ||
        ['api', 'notes' || 'reading-data' || 'reading-time', ...] =>
          LogCategory.reading,
        [
          'api',
          'books' ||
              'cabinets' ||
              'uploads' ||
              'comics' ||
              'groups' ||
              'tags' ||
              'import',
          ...
        ] =>
          LogCategory.library,
        _ => LogCategory.service,
      };
}

class LogChanged implements Exception {
  const LogChanged();
}

/// Only observe the response headers. A streamed response can still fail after
/// this point. The caller separately records completion or interruption.
class LogHttpClient extends http.BaseClient {
  LogHttpClient(this._inner, this._logs, {this.search = false});
  final http.Client _inner;
  final ServiceLog? _logs;
  final bool search;
  int? lastStatus;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    lastStatus = null;
    final timer = Stopwatch()..start();
    final response = await _inner.send(request);
    lastStatus = response.statusCode;
    _logs?.record(search ? LogCategory.search : LogCategory.model,
        operation:
            search ? LogOperation.searchHeaders : LogOperation.modelHeaders,
        level: LogLevel.debug,
        durationMs: timer.elapsedMilliseconds,
        httpStatus: response.statusCode);
    return response;
  }
}
