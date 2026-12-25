import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:flutter/foundation.dart';

/// Manages the active [CloudSyncClient] singleton bound to the configured Anx
/// Cloud server URL and device Bearer token.
class SyncClientFactory {
  static final SyncClientFactory _instance = SyncClientFactory._internal();
  factory SyncClientFactory() => _instance;
  SyncClientFactory._internal();

  static CloudSyncClient? _currentClient;
  static CloudSyncClient? _testClient;
  static (Object?, bool)? _selected;

  static (Object?, bool) get _selection {
    final prefs = Prefs();
    return (
      prefs.prefs.get('${SyncProtocol.anxCloud.name}Info'),
      prefs.cloudSyncEnabled,
    );
  }

  static void permissionsChanged() {
    if (_selected == null) return;
    if (_selected != _selection) {
      initializeCurrentClient();
    }
  }

  /// Returns the active [CloudSyncClient], reinitializing if configuration changed.
  static CloudSyncClient? get currentClient {
    if (_testClient != null) return _testClient;
    if (_selected != null && _selected != _selection) {
      initializeCurrentClient();
    }
    return _currentClient;
  }

  static void initializeCurrentClient() {
    if (_testClient != null) return;
    if (_selected == null) {
      Prefs().addListener(permissionsChanged);
    }
    _currentClient?.close();
    _currentClient = null;
    _selected = _selection;

    final config = getConfigForProtocol(SyncProtocol.anxCloud);
    final url = config['url']?.toString().trim() ?? '';
    final token = config['token']?.toString().trim() ?? '';
    final deviceId = config['deviceId']?.toString().trim() ?? '';
    final libraryId = config['libraryId']?.toString().trim() ?? '';
    if (!CloudSyncClient.isValidServerUrl(url) || token.isEmpty) {
      return;
    }

    late final CloudSyncClient client;
    bool current() =>
        identical(currentClient, client) && Prefs().cloudSyncEnabled;
    client = CloudSyncClient(
      baseUrl: url,
      token: token,
      deviceId: deviceId,
      libraryId: libraryId,
      isCurrent: current,
    );
    _currentClient = client;
  }

  static SyncProtocol getCurrentSyncProtocol() => SyncProtocol.anxCloud;

  static Map<String, dynamic> getConfigForProtocol(SyncProtocol protocol) =>
      Prefs().getSyncInfo(protocol);

  static void saveConfigForProtocol(
    SyncProtocol protocol,
    Map<String, dynamic> config,
  ) {
    Prefs().setSyncInfo(protocol, config);
    initializeCurrentClient();
  }

  static bool get isCurrentClientReady => currentClient?.isConfigured ?? false;

  static List<SyncProtocol> get availableProtocols => const [
        SyncProtocol.anxCloud,
      ];

  static void resetCurrentClient() {
    if (_selected != null) Prefs().removeListener(permissionsChanged);
    _selected = null;
    _currentClient?.close();
    _currentClient = null;
    _testClient = null;
  }

  @visibleForTesting
  static void setClientForTesting(CloudSyncClient? client) {
    resetCurrentClient();
    _testClient = client;
  }
}
