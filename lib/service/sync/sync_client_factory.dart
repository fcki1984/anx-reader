import 'v2/preference_groups.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/service/sync/account_sync_client.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:anx_reader/service/sync/webdav_client.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:flutter/foundation.dart';

enum _Grant {
  v2,
  history,
  general,
  appearance,
  credentials,
  bridge,
  comics,
  vectors,
  vectorUpload,
  vectorDownload,
}

class SyncClientFactory {
  static final SyncClientFactory _instance = SyncClientFactory._internal();
  factory SyncClientFactory() => _instance;
  SyncClientFactory._internal();

  static AccountSyncClient? _currentClient;
  static SyncClientBase? _testConnection;
  static bool _testWithoutConfig = false;
  static WebdavClient? _webdav;
  static (String, Object?, bool)? _selected;
  static Set<Enum> _grants = const {};

  // Compare the stored connection (including the password) before reusing a
  // session. Reading the raw value avoids parsing JSON on every progress tick.
  static (String, Object?, bool) get _selection {
    final prefs = Prefs();
    return (
      prefs.syncProtocol ?? SyncProtocol.webdav.name,
      prefs.prefs.get('webdavInfo'),
      prefs.webdavStatus,
    );
  }

  // Only check the optional permissions on preference changes. Progress
  // callbacks can run many times a second and only need the session identity.
  static Set<Enum> get _permissions {
    final prefs = Prefs();
    return {
      if (prefs.syncComicFiles) _Grant.comics,
      if (prefs.syncV2Enabled) ...{
        _Grant.v2,
        if (prefs.syncAiHistory) _Grant.history,
        if (prefs.syncGeneralSettings) _Grant.general,
        if (prefs.syncAppearanceSettings) _Grant.appearance,
        if (prefs.syncAiApiKeys) _Grant.credentials,
        if (prefs.syncCalibreBridgeEnabled) _Grant.bridge,
        ...ReadingData.enabled,
        ...PreferenceAccess.current().transferGrants,
        if (VectorSettings.enabled) ...{
          _Grant.vectors,
          if (VectorSettings.upload) _Grant.vectorUpload,
          if (VectorSettings.download) _Grant.vectorDownload,
        },
      },
    };
  }

  static void permissionsChanged() {
    if (_selected == null) return;
    if (_selected != _selection) {
      initializeCurrentClient();
    } else if (_currentClient != null) {
      final next = _permissions;
      // A prepared payload may combine several groups in settings.json.
      // Discard the whole session on revocation, even if immediately re-enabled.
      if (!next.containsAll(_grants)) {
        initializeCurrentClient();
      } else {
        _grants = next;
      }
    }
  }

  /// Get the current configured sync client
  static SyncClientBase? get currentClient {
    if (_selected != null && _selected != _selection) initializeCurrentClient();
    return _currentClient;
  }

  /// Create a sync client based on protocol type and configuration
  static SyncClientBase createClient(
    SyncProtocol protocol,
    Map<String, dynamic> config,
  ) {
    switch (protocol) {
      case SyncProtocol.webdav:
        return WebdavClient(
          url: config['url'] ?? '',
          username: config['username'] ?? '',
          password: config['password'] ?? '',
        );
      case SyncProtocol.ftp:
        throw UnimplementedError('FTP client not implemented yet');
      case SyncProtocol.s3:
        throw UnimplementedError('S3 client not implemented yet');
      case SyncProtocol.googleDrive:
        throw UnimplementedError('Google Drive client not implemented yet');
      case SyncProtocol.oneDrive:
        throw UnimplementedError('OneDrive client not implemented yet');
      case SyncProtocol.dropbox:
        throw UnimplementedError('Dropbox client not implemented yet');
    }
  }

  /// Initialize the current client based on user preferences
  static void initializeCurrentClient() {
    if (_selected == null) {
      // Observe each transition, even if nobody requests the client while B
      // is selected and an A request is still in flight.
      Prefs().addListener(permissionsChanged);
    }
    _currentClient = null;
    _webdav?.close();
    _webdav = null;
    _selected = _selection;
    if (_selected!.$1 != SyncProtocol.webdav.name) return;
    final Map<String, dynamic> config;
    try {
      config = getConfigForProtocol(SyncProtocol.webdav);
    } on FormatException {
      return;
    } on TypeError {
      return;
    }
    late final AccountSyncClient client;
    bool current() =>
        identical(currentClient, client) &&
        Prefs().webdavStatus &&
        (_testConnection == null ||
            mapEquals(_testConnection!.config, client.config));
    final SyncClientBase connection;
    if (_testConnection case final fake?) {
      // Tests can supply an offline transport without storing credentials.
      // Never fall back to a real network request when it no longer matches.
      if (config.isNotEmpty) _testWithoutConfig = false;
      if (config.isEmpty && !_testWithoutConfig) return;
      if (config.isNotEmpty &&
          fake.config.isNotEmpty &&
          Prefs().webdavAccountId(config) !=
              Prefs().webdavAccountId(fake.config)) {
        return;
      }
      connection = fake;
    } else {
      if (Prefs().webdavAccountId(config) == null ||
          config['password'] != null && config['password'] is! String) {
        return;
      }
      connection = _webdav = WebdavClient(
        url: config['url'],
        username: config['username'],
        password: config['password'] ?? '',
        isCurrent: current,
      );
    }
    client = AccountSyncClient(connection, current, updateCurrentClientConfig);
    _grants = _permissions;
    _currentClient = client;
  }

  /// Get the currently selected sync protocol from preferences
  static SyncProtocol getCurrentSyncProtocol() {
    final protocolName = Prefs().syncProtocol ?? 'webdav';
    return SyncProtocol.values.firstWhere(
      (p) => p.name == protocolName,
      orElse: () => SyncProtocol.webdav,
    );
  }

  /// Get configuration for a specific protocol
  static Map<String, dynamic> getConfigForProtocol(SyncProtocol protocol) {
    return Prefs().getSyncInfo(protocol);
  }

  /// Update the current client configuration
  static void updateCurrentClientConfig(Map<String, dynamic> newConfig) {
    final protocol = getCurrentSyncProtocol();
    // A password-only update keeps the existing destination. Never fill in
    // credentials from the previous account when the destination changes.
    final passwordOnly =
        newConfig.length == 1 && newConfig.containsKey('password');
    saveConfigForProtocol(protocol, {
      if (passwordOnly) ...getConfigForProtocol(protocol),
      ...newConfig,
    });
    if (_selected == null) initializeCurrentClient();
  }

  /// Save configuration for a specific protocol
  static void saveConfigForProtocol(
      SyncProtocol protocol, Map<String, dynamic> config) {
    Prefs().setSyncInfo(protocol, config);
  }

  /// Switch to a different sync protocol
  static void switchProtocol(SyncProtocol newProtocol) {
    Prefs().syncProtocol = newProtocol.name;
    initializeCurrentClient();
  }

  /// Check if current client is configured and ready
  static bool get isCurrentClientReady {
    return currentClient?.isConfigured ?? false;
  }

  /// Get list of available sync protocols
  static List<SyncProtocol> get availableProtocols {
    return [
      SyncProtocol.webdav,
      // Add other protocols as they are implemented
      // SyncProtocol.ftp,
      // SyncProtocol.s3,
      // SyncProtocol.googleDrive,
      // SyncProtocol.oneDrive,
      // SyncProtocol.dropbox,
    ];
  }

  /// Reset current client (for logout or configuration changes)
  static void resetCurrentClient() {
    if (_selected != null) Prefs().removeListener(permissionsChanged);
    _grants = const {};
    _selected = null;
    _currentClient = null;
    _testConnection = null;
    _testWithoutConfig = false;
    _webdav?.close();
    _webdav = null;
  }

  @visibleForTesting
  static void setClientForTesting(SyncClientBase? client) {
    resetCurrentClient();
    if (client == null) return;
    _testConnection = client;
    _testWithoutConfig = true;
    initializeCurrentClient();
  }
}
