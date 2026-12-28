import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'local_semantic.dart';
import 'model_download.dart';

/// LocalModel.key and file digests from the Android/Windows installer.
/// A path, an arbitrary encoder or an endpoint can never be supplied via HTTP.
enum SemanticModel {
  bge(
      'BGE-small-zh-v1.5',
      'bge-small-zh-v1.5',
      '75c43b069aac4d136ba6bc1122f995fedcfd2781',
      512,
      24010842,
      439125,
      '15b717c382bcb518ba457b93ea6850ede7f4f1cd8937454aa06972366cd19bcc',
      '48cea5d44424912a6fd1ea647bf4fe50b55ab8b1e5879c3275f80e339e8fae26'),
  e5(
      'multilingual-E5-small',
      'multilingual-e5-small',
      '761b726dd34fb83930e26aab4e9ac3899aa1fa78',
      384,
      118308185,
      17082730,
      'f80102d3f2a1229f387d3c81909990d8945513e347b0eab049f7de3c6f98c193',
      '0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39');

  const SemanticModel(this.title, this.repo, this.revision, this.width,
      this.modelBytes, this.tokenizerBytes, this.weights, this.tokenizer);
  final String title, repo, revision, weights, tokenizer;
  String get key => '$repo-${revision.substring(0, 8)}';
  Uri get source =>
      Uri.https('huggingface.co', '/Xenova/$repo/resolve/$revision/');
  final int width, modelBytes, tokenizerBytes;

  String? get directory {
    final env = Platform.environment;
    if (env['ANX_LOCAL_ENCODER'] == name &&
        env['ANX_LOCAL_MODEL_DIR']?.isNotEmpty == true) {
      return env['ANX_LOCAL_MODEL_DIR'];
    }
    final root = env['ANX_LOCAL_MODELS_DIR'];
    return root == null || root.isEmpty ? null : p.join(root, name);
  }
}

/// Verify the read-only installation first, then the optional imported copy.
/// A model file is never executed or loaded before the pair passes verification.
class ModelFiles {
  ModelFiles(String dataDir)
      : root = Directory(p.join(dataDir, 'search-models'));
  final Directory root;
  Directory imported(SemanticModel model) =>
      Directory(p.join(root.path, model.key));
  final _directories = <SemanticModel, String>{};
  final _busy = <SemanticModel>{};
  bool get runtime {
    final script = Platform.environment['ANX_LOCAL_WORKER'];
    return script != null && File(script).existsSync();
  }

  LocalSemantic worker(SemanticModel model) => LocalSemantic(
      model: model.name,
      directory: _directories[model]!,
      script: Platform.environment['ANX_LOCAL_WORKER']!);
  String? source(SemanticModel model) {
    final path = _directories[model];
    return path == null
        ? null
        : path == imported(model).path
            ? 'imported'
            : 'mounted';
  }

  SemanticModel? downloading;
  final errors = <SemanticModel, String>{};
  ModelDownload? _download;
  Future<void>? _task;
  Future<void> get idle => _task ?? Future.value();
  Directory _staging(SemanticModel model) =>
      Directory('${imported(model).path}.download');
  int downloaded(SemanticModel model) {
    var size = 0;
    for (final name in ['model.onnx', 'tokenizer.json']) {
      final stat = FileStat.statSync(p.join(_staging(model).path, name));
      if (stat.type == FileSystemEntityType.file) size += stat.size;
    }
    return size;
  }

  void pause() => _download?.cancel();

  void start(SemanticModel model, {http.Client Function()? client}) {
    if (_task != null || imported(model).existsSync() || !_busy.add(model)) {
      throw StateError('Model busy');
    }
    downloading = model;
    errors.remove(model);
    final download = _download = ModelDownload(client?.call() ?? http.Client());
    _task = _fetch(model, download).catchError((Object error) {
      if (!download.cancelled)
        errors[model] = error is FormatException
            ? '模型完整性校验未通过，请重试或手动导入。'
            : '未能完成下载，请检查云库网络和空间后继续。';
    }).whenComplete(() {
      _busy.remove(model);
      download.cancel();
      _download = null;
      downloading = null;
      _task = null;
    });
  }

  Future<void> _fetch(SemanticModel model, ModelDownload download) async {
    if (await available(model) || download.cancelled) return;
    final dir = await _staging(model).create(recursive: true);
    await download.fetch(
        dir,
        'model.onnx',
        model.source.resolve('onnx/model_quantized.onnx'),
        model.modelBytes,
        (path) => _check(path, model.weights));
    if (download.cancelled) return;
    await download.fetch(
        dir,
        'tokenizer.json',
        model.source.resolve('tokenizer.json'),
        model.tokenizerBytes,
        (path) => _check(path, model.tokenizer));
    if (download.cancelled) return;
    final target = imported(model);
    if (!target.existsSync()) await dir.rename(target.path);
  }

  void clearPartial(SemanticModel model) {
    if (_busy.contains(model)) throw StateError('Model busy');
    final dir = _staging(model);
    _removePair(dir);
    errors.remove(model);
  }

  void _removePair(Directory dir) {
    for (final name in ['model.onnx', 'tokenizer.json']) {
      final file = File(p.join(dir.path, name));
      if (file.existsSync()) file.deleteSync();
    }
    if (dir.existsSync()) dir.deleteSync();
  }

  /// Wire format is the exact weight bytes immediately followed by the
  /// tokenizer bytes. No archive unpacking or client-supplied paths.
  Future<void> install(SemanticModel model, Stream<List<int>> body) async {
    if (!_busy.add(model)) throw StateError('Model busy');
    Directory? stage;
    try {
      if (await available(model)) throw StateError('Model already installed');
      await root.create(recursive: true);
      stage = await root.createTemp('import-');
      var remaining = model.modelBytes + model.tokenizerBytes;
      final weights = await File(p.join(stage.path, 'model.onnx'))
          .open(mode: FileMode.write);
      try {
        final tokenizer = await File(p.join(stage.path, 'tokenizer.json'))
            .open(mode: FileMode.write);
        try {
          await for (final bytes in body.timeout(const Duration(seconds: 60))) {
            if (bytes.length > remaining)
              throw const FormatException('Unexpected size');
            final boundary =
                (remaining - model.tokenizerBytes).clamp(0, bytes.length);
            if (boundary > 0) await weights.writeFrom(bytes, 0, boundary);
            if (boundary < bytes.length)
              await tokenizer.writeFrom(bytes, boundary);
            remaining -= bytes.length;
          }
        } finally {
          await tokenizer.close();
        }
      } finally {
        await weights.close();
      }
      if (remaining != 0 ||
          !await _check(p.join(stage.path, 'model.onnx'), model.weights) ||
          !await _check(
              p.join(stage.path, 'tokenizer.json'), model.tokenizer)) {
        throw const FormatException('Model mismatch');
      }
      final dest = imported(model);
      if (await dest.exists()) throw StateError('Model already installed');
      await stage.rename(dest.path);
      stage = null;
      errors.remove(model);
      _removePair(_staging(model));
    } finally {
      _busy.remove(model);
      if (stage != null && await stage.exists())
        await stage.delete(recursive: true);
    }
  }

  void remove(SemanticModel model) {
    if (!_busy.add(model)) throw StateError('Model busy');
    try {
      final dir = imported(model);
      // Only remove the two files managed here. Never touch the operator mount.
      _removePair(dir);
      _directories.remove(model);
    } finally {
      _busy.remove(model);
    }
  }

  final _verified = <String, ({FileStat stamp, Future<bool> result})>{};
  static Future<bool> _check(String path, String expected) =>
      Isolate.run(() async {
        try {
          return (await sha256.bind(File(path).openRead()).first).toString() ==
              expected;
        } on FileSystemException {
          return false;
        }
      });
  Future<bool> available(SemanticModel model) async {
    final mounted = model.directory;
    for (final dir in [if (mounted != null) mounted, imported(model).path]) {
      if (await _validFiles(model, dir)) {
        _directories[model] = dir;
        return runtime;
      }
    }
    _directories.remove(model);
    return false;
  }

  Future<bool> _validFiles(SemanticModel model, String dir) async {
    for (final item in {
      'model.onnx': model.weights,
      'tokenizer.json': model.tokenizer
    }.entries) {
      final path = p.join(dir, item.key);
      final stat = await FileStat.stat(path);
      if (stat.type != FileSystemEntityType.file ||
          stat.size !=
              (item.key == 'model.onnx'
                  ? model.modelBytes
                  : model.tokenizerBytes)) return false;
      final old = _verified[path];
      if (old == null ||
          old.stamp.modified != stat.modified ||
          old.stamp.changed != stat.changed ||
          old.stamp.size != stat.size) {
        _verified[path] = (stamp: stat, result: _check(path, item.value));
      }
      if (!await _verified[path]!.result) return false;
    }
    return true;
  }
}
