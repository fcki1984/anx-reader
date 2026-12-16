import 'package:flutter/services.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:pubspec_parse/pubspec_parse.dart';

Future<String> getAppVersion() async {
  final pubspecContent = await rootBundle.loadString('pubspec.yaml');
  final pubspec = Pubspec.parse(pubspecContent);
  return pubspec.version.toString();
}

/// Compare release precedence, ignoring platform-specific build numbers.
bool? hasNewerRelease(String current, String remote) {
  Version parse(String value) => Version.parse(
      value.trim().replaceFirst(RegExp(r'^[vV]'), '').split('+').first);
  try {
    return parse(remote) > parse(current);
  } on FormatException {
    return null;
  }
}
