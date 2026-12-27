import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'dart:io';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

@visibleForTesting
Directory? testTempDirOverride;

Future<Directory> getAnxTempDir() async {
  if (testTempDirOverride != null) {
    return LibraryWorkspace.directory(testTempDirOverride!);
  }
  switch (AnxPlatform.type) {
    case AnxPlatformEnum.android:
    case AnxPlatformEnum.ohos:
    case AnxPlatformEnum.windows:
    case AnxPlatformEnum.linux:
    case AnxPlatformEnum.macos:
    case AnxPlatformEnum.ios:
      return LibraryWorkspace.directory(await getTemporaryDirectory());
  }
}
