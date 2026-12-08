import 'dart:convert';

import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:crypto/crypto.dart';

class FontModel {
  final String label;
  final String name;
  String path;

  FontModel({
    required this.label,
    required this.name,
    required this.path,
  });

  static const Set<String> _sentinelNames = {
    'book',
    'system',
    'download',
    'newFont',
  };

  static const Set<String> _sentinelPaths = {
    '',
    'book',
    'system',
    'download',
    'newFont',
    'newFount',
  };

  static bool isBuiltInSentinel({String? name, String? path}) {
    return (name != null && _sentinelNames.contains(name)) ||
        (path != null && _sentinelPaths.contains(path));
  }

  /// Generates a deterministic, CSS-safe `font-family` identifier from the
  /// font filename so importing/deleting other fonts never shifts names.
  static String cssFamilyForFileName(String fileName) {
    final digest = sha1.convert(utf8.encode(fileName)).toString();
    return 'anxFont_${digest.substring(0, 12)}';
  }

  static String _decodeLastSegment(String rawPath) {
    if (rawPath.isEmpty) return '';
    final normalized = rawPath.replaceAll('\\', '/');
    final last = normalized.split('/').last;
    try {
      return Uri.decodeComponent(last);
    } catch (_) {
      return last;
    }
  }

  String toJson() {
    return jsonEncode({
      'label': label,
      'name': name,
      'path': litePath,
    });
  }

  String get litePath {
    if (_sentinelPaths.contains(path)) {
      return path;
    }
    return _decodeLastSegment(path);
  }

  static FontModel fromJson(String fontJson) {
    final Map<String, dynamic> json =
        (jsonDecode(fontJson) as Map).cast<String, dynamic>();
    final label = json['label']?.toString() ?? '';
    final rawName = json['name']?.toString() ?? 'book';
    final rawPath = _decodeLastSegment(json['path']?.toString() ?? '');

    if (isBuiltInSentinel(name: rawName, path: rawPath)) {
      final resolvedPath =
          rawName == 'book' || rawName == 'system' ? rawName : rawPath;
      return FontModel(
        label: label,
        name: rawName,
        path: resolvedPath,
      );
    }

    final stableName = rawName.startsWith('anxFont_')
        ? rawName
        : cssFamilyForFileName(rawPath);

    return FontModel(
      label: label,
      name: stableName,
      path: Server().fontUrl(rawPath),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FontModel &&
          runtimeType == other.runtimeType &&
          litePath == other.litePath;

  @override
  int get hashCode => litePath.hashCode;
}
