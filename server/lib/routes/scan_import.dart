import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:uuid/uuid.dart';

import '../import/book_importer.dart';
import 'api_helpers.dart';
import 'upload_body.dart';

/// The host mounts the inbox read-only. Browsers can select a scanned file
/// from their session, never a path elsewhere on the server.
class ScanImport {
  ScanImport(String path) : _root = Directory(path);

  final Directory _root;
  final _signer = Hmac(sha256, utf8.encode(const Uuid().v4()));

  static bool _candidate(String name) =>
      name.isNotEmpty &&
      !name.startsWith('.') &&
      !name.startsWith('~') &&
      !name.contains(RegExp(r'[/\\\x00-\x1f]')) &&
      !RegExp(r'\.(?:tmp|part|partial|crdownload|download)\.',
              caseSensitive: false)
          .hasMatch(name) &&
      BookImporter.supported(name);

  bool get _ready =>
      FileSystemEntity.typeSync(_root.path, followLinks: false) ==
      FileSystemEntityType.directory;

  String _version(Request req, String name, FileStat stat) {
    final who = requirePrincipal(req);
    return _signer
        .convert(utf8.encode(jsonEncode([
          req.headers['x-anx-library'],
          req.headers['x-anx-generation'],
          who.deviceId,
          who.sessionHash,
          name,
          stat.size,
          stat.modified.microsecondsSinceEpoch,
          stat.changed.microsecondsSinceEpoch,
        ])))
        .toString();
  }

  Future<Response> list(Request req) async {
    const unavailable =
        UploadFailure(503, 'inbox_unavailable', 'Check the import mount.');
    if (!_ready) return unavailable.response();
    final items = <Map<String, dynamic>>[];
    try {
      await for (final entity in _root.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!_candidate(name)) continue;
        final stat = await entity.stat();
        if (stat.type != FileSystemEntityType.file) continue;
        final status = stat.size == 0
            ? 'empty'
            : stat.size > maxUploadBytes
                ? 'too_large'
                : DateTime.now().difference(stat.modified).inSeconds < 2
                    ? 'writing'
                    : 'ready';
        items.add({
          'name': name,
          'size': stat.size,
          'status': status,
          if (status == 'ready') 'version': _version(req, name, stat),
        });
      }
      return jsonOk({'items': items});
    } on FileSystemException {
      return unavailable.response();
    }
  }

  Future<({String name, Stream<List<int>> input})> selected(Request req) async {
    final body = await readJsonBody(req, maxBytes: 4096);
    final name = body['name'], version = body['version'];
    if (name is! String || !_candidate(name) || version is! String) {
      throw const UploadFailure(
          400, 'invalid_selection', 'Select a scanned file.');
    }
    final file = File(p.join(_root.path, name));
    FileStat verify() {
      const changed =
          UploadFailure(409, 'inbox_changed', 'Scan the folder again.');
      if (!_ready ||
          FileSystemEntity.typeSync(file.path, followLinks: false) !=
              FileSystemEntityType.file) throw changed;
      final stat = file.statSync();
      if (stat.type != FileSystemEntityType.file ||
          _version(req, name, stat) != version) throw changed;
      return stat;
    }

    Stream<List<int>> read() async* {
      final size = verify().size;
      try {
        yield* checkedUpload(file.openRead(),
            limit: maxUploadBytes, expected: size);
      } on FileSystemException {
        verify();
        throw const UploadFailure(
            503, 'inbox_read_failed', 'Cannot read the selected file.');
      } on UploadFailure {
        verify();
        rethrow;
      }
      // The importer has not promoted its private temporary copy yet.
      verify();
    }

    return (name: name, input: read());
  }
}
