import 'dart:ffi';

import 'package:flutter/services.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:pubspec_parse/pubspec_parse.dart';

Future<String> getAppVersion() async {
  final pubspecContent = await rootBundle.loadString('pubspec.yaml');
  final pubspec = Pubspec.parse(pubspecContent);
  return pubspec.version.toString();
}

const forkRepository = 'fcki1984/anx-reader';
const latestReleaseApi =
    'https://api.github.com/repos/$forkRepository/releases/latest';
final _stableTag = RegExp(r'^fork-(\d+\.\d+\.\d+)-[0-9a-f]{7,40}$');

typedef ForkRelease = ({
  String version,
  Uri page,
  String notes,
  List<String> assets,
});

/// Only offer a published fork build with an installer usable by this app.
ForkRelease? forkReleaseFor(Object? data, Abi abi) {
  if (data is! Map ||
      data['draft'] != false ||
      data['prerelease'] != false ||
      data['tag_name'] is! String ||
      data['assets'] is! List) {
    return null;
  }
  final tag = data['tag_name'] as String;
  final version = _stableTag.firstMatch(tag)?.group(1);
  if (version == null) return null;
  final android = switch (abi) {
    Abi.androidArm64 => 'arm64-v8a',
    Abi.androidArm => 'armeabi-v7a',
    Abi.androidX64 => 'x86_64',
    _ => null,
  };
  final names = {
    if (android != null) ...[
      'Anx-Reader-android-$version-$android.apk',
      'Anx-Reader-android-$version-universal.apk',
    ],
    if (abi == Abi.windowsX64) ...[
      'Anx-Reader-windows-$version.exe',
      'Anx-Reader-windows-$version.zip',
    ],
  };
  final uploaded = (data['assets'] as List)
      .where((asset) =>
          asset is Map &&
          asset['state'] == 'uploaded' &&
          asset['size'] is int &&
          asset['size'] > 0 &&
          names.contains(asset['name']))
      .map((asset) => asset['name'] as String)
      .toSet();
  if (uploaded.isEmpty) return null;
  return (
    version: version,
    assets: names.where(uploaded.contains).toList(),
    page: Uri.https('github.com', '/$forkRepository/releases/tag/$tag'),
    notes: data['body'] is String ? data['body'] as String : '',
  );
}

/// Compare release precedence, ignoring platform-specific build numbers.
bool? hasNewerRelease(String current, String remote) {
  Version parse(String value) => Version.parse(
      value.trim().replaceFirst(RegExp(r'^[vV]'), '').split('+').first);
  try {
    final version = _stableTag.firstMatch(remote)?.group(1) ?? remote;
    return parse(version) > parse(current);
  } on FormatException {
    return null;
  }
}
