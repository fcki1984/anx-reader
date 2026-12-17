import 'dart:ffi';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:anx_reader/utils/app_version.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('restoring old settings cannot roll back the seen release notes',
      () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = Prefs();
    await prefs.initPrefs();
    prefs.lastAppVersion = '2.0.0-rc.1+6813';
    await prefs.applyPrefsBackupMap({
      'lastAppVersion': {'type': 'string', 'value': '1.19.5+6750'},
      'bookshelfListView': {'type': 'bool', 'value': true},
    });
    expect(prefs.lastAppVersion, '2.0.0-rc.1+6813');
    expect(prefs.bookshelfListView, isTrue);
    expect(
        await prefs.buildPrefsBackupMap(), isNot(contains('lastAppVersion')));
  });

  test('release candidates compare by semantic version, not platform build',
      () {
    expect(hasNewerRelease('1.19.5-reading.16+6812', 'v2.0.0-rc.1'), true);
    expect(hasNewerRelease('2.0.0-rc.1', 'v2.0.0'), true);
    expect(hasNewerRelease('2.0.0-rc.2', '2.0.0-rc.10'), true);
    expect(hasNewerRelease('2.0.0-rc.1+6813', 'v2.0.0-rc.1+6814'), false);
    expect(hasNewerRelease('2.0.0-rc.1', 'v1.19.5'), false);
    expect(hasNewerRelease('2.0.0', '2.0.0-rc.1'), false);
  });

  const tag = 'fork-2.0.2-b9cf45a';
  Map<String, Object> asset(String name) =>
      {'name': name, 'state': 'uploaded', 'size': 100};
  final apk = asset('Anx-Reader-android-2.0.2-universal.apk');
  final release = {
    'tag_name': tag,
    'draft': false,
    'prerelease': false,
    'assets': [apk],
    'body': 'First line\nSecond line',
    'html_url': 'https://example.invalid',
  };

  test('the checked stable fork tag determines the version and download page',
      () {
    expect(latestReleaseApi,
        'https://api.github.com/repos/fcki1984/anx-reader/releases/latest');
    final found = forkReleaseFor(release, Abi.androidArm64)!;
    expect(found.version, '2.0.2');
    expect(found.notes, release['body']);
    expect(found.page.toString(),
        'https://github.com/fcki1984/anx-reader/releases/tag/$tag');
    expect(hasNewerRelease('2.0.1+6820', tag), isTrue);
    expect(hasNewerRelease('2.0.2-rc.3', tag), isTrue);
    expect(hasNewerRelease('2.0.2+6821', tag), isFalse);
    expect(hasNewerRelease('2.0.10', tag), isFalse);
  });

  test('drafts, previews and malformed release data never offer an upgrade',
      () {
    for (final data in [
      null,
      {'version': '2.0.2'},
      {...release, 'draft': true},
      {...release, 'prerelease': true},
      for (final badTag in [
        'v2.0.2',
        'fork-2.0.2-rc.1-b9cf45a',
        'fork-2.0.2-reading.16-b9cf45a',
        'fork-2.0.2-nightly',
        'fork-2.0.2-b9cf45a/extra',
      ])
        {...release, 'tag_name': badTag},
      for (final badAsset in [
        null,
        {...apk, 'state': 'starter'},
        {...apk, 'size': 0},
        asset('Anx-Reader-android-2.0.1-universal.apk'),
        asset('Source code.zip'),
      ])
        {
          ...release,
          'assets': [badAsset]
        },
      {...release, 'assets': []},
    ]) {
      expect(forkReleaseFor(data, Abi.androidArm64), isNull, reason: '$data');
    }
  });

  test('requires a published package for this platform and Android ABI', () {
    for (final pair in {
      Abi.androidArm: 'armeabi-v7a',
      Abi.androidArm64: 'arm64-v8a',
      Abi.androidX64: 'x86_64',
    }.entries) {
      final split = {
        ...release,
        'assets': [asset('Anx-Reader-android-2.0.2-${pair.value}.apk')],
      };
      expect(forkReleaseFor(split, pair.key), isNotNull);
      expect(forkReleaseFor(release, pair.key), isNotNull);
      expect(forkReleaseFor(split, Abi.windowsX64), isNull);
      if (pair.key != Abi.androidArm64) {
        expect(forkReleaseFor(split, Abi.androidArm64), isNull);
      }
    }
    for (final extension in ['exe', 'zip']) {
      final windows = {
        ...release,
        'assets': [asset('Anx-Reader-windows-2.0.2.$extension')],
      };
      expect(forkReleaseFor(windows, Abi.windowsX64), isNotNull);
      expect(forkReleaseFor(windows, Abi.androidArm64), isNull);
      expect(forkReleaseFor(windows, Abi.linuxX64), isNull);
    }
  });

  test('unrecognized responses do not report an available update', () {
    for (final remote in ['', 'unknown', 'v2.0', '2.x.0']) {
      expect(hasNewerRelease('2.0.0-rc.1', remote), isNull);
    }
  });
}
