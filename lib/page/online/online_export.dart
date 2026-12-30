import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_file_dialog/flutter_file_dialog.dart';

const _textLimit = 12 * 1024 * 1024;
const _imageLimit = 16 * 1024 * 1024;

const _extensions = {
  'epub',
  'pdf',
  'cbz',
  'mobi',
  'azw3',
  'fb2',
  'zip',
  'txt',
  'md',
  'json',
  'csv',
  'png',
};

bool _validName(Object? value) =>
    value is String &&
    value.isNotEmpty &&
    value.length <= 240 &&
    value != '.' &&
    value != '..' &&
    !value.contains(RegExp(r'[/\\\x00-\x1f]')) &&
    _extensions.contains(value.split('.').last.toLowerCase());

String? _mimeFor(String value) => switch (value.toLowerCase()) {
      'text/plain' ||
      'text/markdown;charset=utf-8' ||
      'text/markdown' ||
      'text/csv' ||
      'application/json' ||
      'image/png' ||
      'application/pdf' ||
      'application/zip' ||
      'application/epub+zip' ||
      'application/octet-stream' =>
        value,
      _ => null,
    };

@visibleForTesting
abstract interface class OnlineExportPicker {
  Future<String?> saveMobile(String sourcePath, String fileName, String mime);
  Future<String?> saveDesktop(String fileName, String mime);
  bool get mobile;
  bool get windows;
}

class _SystemOnlineExportPicker implements OnlineExportPicker {
  const _SystemOnlineExportPicker();

  @override
  bool get mobile => Platform.isAndroid || Platform.isIOS;

  @override
  bool get windows => Platform.isWindows;

  @override
  Future<String?> saveMobile(String sourcePath, String fileName, String mime) =>
      FlutterFileDialog.saveFile(
        params: SaveFileDialogParams(
          sourceFilePath: sourcePath,
          fileName: fileName,
          mimeTypesFilter: [mime],
          localOnly: true,
        ),
      );

  @override
  Future<String?> saveDesktop(String fileName, String mime) {
    final extension = fileName.split('.').last.toLowerCase();
    return FilePicker.platform.saveFile(
      fileName: fileName,
      type: FileType.custom,
      allowedExtensions: [extension],
    );
  }
}

@visibleForTesting
OnlineExportPicker onlineExportPicker = const _SystemOnlineExportPicker();

/// Save one narrow, validated export request from the trusted online WebView.
/// Large book bytes are downloaded by [CloudSyncClient] directly to a temp
/// file and never cross the JavaScript bridge.
Future<bool> exportOnlineFile(
  OnlineConnection connection,
  Map message,
  bool Function() current,
) async {
  if (!current() || !connection.online || message['type'] != 'export') {
    return false;
  }
  final fileName = message['fileName'];
  if (!_validName(fileName)) return false;
  final name = fileName as String;
  final mime = _mimeFor(message['mimeType'] is String
      ? message['mimeType'] as String
      : name.endsWith('.png')
          ? 'image/png'
          : 'application/octet-stream');
  final kind = message['kind'];
  if (mime == null || !const {'text', 'image', 'bookOriginal'}.contains(kind)) {
    return false;
  }

  final temp = await Directory.systemTemp.createTemp('anx-online-export-');
  final staged = File('${temp.path}/$name');
  try {
    if (kind == 'bookOriginal') {
      final key = message['bookKey'];
      final expectedSha = message['expectedSha256'];
      if (key is! String ||
          key.isEmpty ||
          expectedSha is! String ||
          !RegExp(r'^[0-9a-f]{64}$', caseSensitive: false)
              .hasMatch(expectedSha)) {
        return false;
      }
      await connection.run(() => connection.client.downloadOriginalFile(
            bookKey: key,
            expectedSha256: expectedSha,
            destPath: staged.path,
          ));
    } else if (kind == 'text') {
      final content = message['content'];
      if (content is! String) return false;
      final bytes = utf8.encode(content);
      if (bytes.length > _textLimit) return false;
      await staged.writeAsBytes(bytes, flush: true);
    } else {
      final encoded = message['base64'];
      if (encoded is! String || encoded.length > (_imageLimit * 4 ~/ 3) + 8) {
        return false;
      }
      final bytes = base64Decode(encoded);
      if (bytes.isEmpty || bytes.length > _imageLimit) return false;
      if (!_isPng(bytes)) return false;
      await staged.writeAsBytes(bytes, flush: true);
    }

    if (!current() || !connection.online) return false;
    if (onlineExportPicker.mobile) {
      final saved =
          await onlineExportPicker.saveMobile(staged.path, name, mime);
      return saved != null;
    }
    final destination = await onlineExportPicker.saveDesktop(name, mime);
    if (destination == null || destination.isEmpty || !current()) return false;
    final output = File(destination);
    var created = false;
    try {
      await output.create(exclusive: true);
      created = true;
      final sink = await output.open(mode: FileMode.writeOnly);
      try {
        await for (final chunk in staged.openRead()) {
          if (!current() || !connection.online) {
            throw const _ExportInterrupted();
          }
          await sink.writeFrom(chunk);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      return true;
    } on FileSystemException {
      if (onlineExportPicker.windows) return false;
      rethrow;
    } catch (_) {
      if (created) await output.delete().catchError((_) => output);
      rethrow;
    }
  } on _ExportInterrupted {
    return false;
  } catch (_) {
    return false;
  } finally {
    await temp.delete(recursive: true).catchError((_) => temp);
  }
}

bool _isPng(Uint8List bytes) =>
    bytes.length >= 8 &&
    listEquals(bytes.sublist(0, 8), const [137, 80, 78, 71, 13, 10, 26, 10]);

class _ExportInterrupted implements Exception {
  const _ExportInterrupted();
}
