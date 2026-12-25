import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/version_check_type.dart';
import 'package:anx_reader/utils/app_version.dart';
import 'package:anx_reader/utils/log/common.dart';

/// Read the bundled version before the first frame. A missing asset must
/// never block access to the library or overwrite the last known version.
class InitializationCheck {
  static String? _version;
  static String? get currentVersion => _version;

  static Future<void> init() async {
    try {
      _version = await getAppVersion();
    } catch (error) {
      _version = null;
      AnxLog.warning('Cannot read app version (${error.runtimeType})');
    }
  }

  static VersionCheckType get status {
    final last = Prefs().lastAppVersion;
    if (_version == null || last == _version) return VersionCheckType.normal;
    return last == null
        ? VersionCheckType.firstLaunch
        : VersionCheckType.updated;
  }

  static void acknowledge() {
    if (_version != null) Prefs().lastAppVersion = _version;
  }
}
