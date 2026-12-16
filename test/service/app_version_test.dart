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

  test('unrecognized responses do not report an available update', () {
    for (final remote in ['', 'unknown', 'v2.0', '2.x.0']) {
      expect(hasNewerRelease('2.0.0-rc.1', remote), isNull);
    }
  });
}
