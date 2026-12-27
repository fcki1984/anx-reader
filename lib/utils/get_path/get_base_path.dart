import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

String documentPath = '';

@visibleForTesting
String? testDocumentsPathOverride;

/// Runtime fallback set when macOS Documents -> Application Support migration
/// fails, keeping documents, database, and log paths anchored to the original
/// intact Documents directory instead of a partially copied target directory.
bool macosUseLegacyDocumentsPath = false;

/// Check if a path is accessible (can read and write)
Future<bool> _isPathAccessible(String path) async {
  try {
    final dir = Directory(path);
    if (!dir.existsSync()) return false;

    // Try to create and delete a test file to verify write permission
    final probe = await dir.createTemp('.anx-check-');
    await probe.delete();
    return true;
  } catch (e) {
    AnxLog.warning('Path not accessible: $path, error: $e');
    return false;
  }
}

Future<String> getAnxDocumentsPath() async {
  if (testDocumentsPathOverride != null) {
    return (await LibraryWorkspace.directory(
            Directory(testDocumentsPathOverride!)))
        .path;
  }
  if (LibraryWorkspace.cloud) return (await LibraryWorkspace.support()).path;
  // Windows only: Check for custom storage path first
  if (AnxPlatform.isWindows) {
    final customPath = Prefs().customStoragePath;
    if (customPath != null) {
      // Verify the path is still accessible (permission may have been revoked)
      if (await _isPathAccessible(customPath)) {
        return customPath;
      } else {
        // Permission lost, clear the custom path
        AnxLog.warning(
            'Custom storage path no longer accessible, resetting to default');
        Prefs().customStoragePath = null;
      }
    }
  }

  final directory = await getApplicationDocumentsDirectory();
  switch (AnxPlatform.type) {
    case AnxPlatformEnum.android:
    case AnxPlatformEnum.ohos:
      return directory.path;
    case AnxPlatformEnum.windows:
    case AnxPlatformEnum.linux:
      return (await getApplicationSupportDirectory()).path;
    case AnxPlatformEnum.macos:
      if (macosUseLegacyDocumentsPath) {
        return directory.path;
      }
      return (await getApplicationSupportDirectory()).path;
    case AnxPlatformEnum.ios:
      return (await getApplicationSupportDirectory()).path;
  }
}

Future<Directory> getAnxDocumentDir() async {
  return Directory(await getAnxDocumentsPath());
}

Future<void> initBasePath() async {
  Directory appDocDir = await getAnxDocumentDir();
  documentPath = appDocDir.path;
  debugPrint('documentPath: $documentPath');
  final fileDir = getFileDir();
  final coverDir = getCoverDir();
  final fontDir = getFontDir();
  final bgimgDir = getBgimgDir();
  if (!fileDir.existsSync()) {
    fileDir.createSync(recursive: true);
  }
  if (!coverDir.existsSync()) {
    coverDir.createSync(recursive: true);
  }
  if (!fontDir.existsSync()) {
    fontDir.createSync(recursive: true);
  }
  if (!bgimgDir.existsSync()) {
    bgimgDir.createSync(recursive: true);
  }
}

String getBasePath(String path) {
  // Older Windows libraries stored backslashes. Keep the row unchanged
  // while opening the same file that sync writes on this device.
  final relative = Platform.isWindows
      ? path.replaceAll('/', '\\')
      : path.replaceAll('\\', '/');
  return '$documentPath${Platform.pathSeparator}$relative';
}

Directory getFontDir({String? path}) {
  path ??= documentPath;
  return Directory('$path${Platform.pathSeparator}font');
}

Directory getCoverDir({String? path}) {
  path ??= documentPath;
  return Directory('$path${Platform.pathSeparator}cover');
}

Directory getFileDir({String? path}) {
  path ??= documentPath;
  return Directory('$path${Platform.pathSeparator}file');
}

Directory getBgimgDir({String? path}) {
  path ??= documentPath;
  return Directory('$path${Platform.pathSeparator}bgimg');
}
