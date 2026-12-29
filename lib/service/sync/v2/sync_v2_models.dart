export 'package:anx_sync_core/anx_sync_core.dart'
    show
        DeviceManifest,
        DeviceStateSnapshot,
        FolderOrder,
        ProgressJumpNotice,
        ReadingTimeClearedRecord,
        ReadingTimeCounterRecord,
        SyncBookRecord,
        SyncBookTagRecord,
        SyncGroupRecord,
        SyncKeyBuilder,
        SyncNoteRecord,
        SyncTagRecord,
        SyncThemeRecord,
        externalBridgeDeviceId,
        syncV2SchemaVersion;

/// Structured sync diagnostic event displayed in Sync Settings / Bottom Sheet.
class SyncDiagnosticEntry {
  const SyncDiagnosticEntry({
    required this.timestampIso,
    required this.level,
    required this.summary,
    this.details,
  });

  final String timestampIso;
  final String level; // info | warning | error
  final String summary;
  final String? details;
}

/// Summary of a known device registered with Anx Cloud.
class SyncKnownDeviceInfo {
  const SyncKnownDeviceInfo({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.lastSeenIso,
    this.stateHash,
    this.revoked = false,
    this.isCurrent = false,
  });

  final String deviceId;
  final String deviceName;
  final String platform;
  final String lastSeenIso;
  final String? stateHash;
  final bool revoked;
  final bool isCurrent;
}
