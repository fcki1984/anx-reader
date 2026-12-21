/// Non-secret settings that can follow a source device independently.
enum SourceGroup { general, models, translation, appearance }

class SourceDevice {
  const SourceDevice({
    required this.id,
    required this.name,
    required this.uploadedAt,
    required this.values,
    required this.supported,
  });

  final String id;
  final String name;
  final DateTime? uploadedAt;

  /// A flat preference backup without credentials or per-key sync metadata.
  final Map<String, dynamic> values;
  final bool supported;
}

class SettingsSourceView {
  const SettingsSourceView({
    required this.localId,
    required this.sourceId,
    required this.devices,
    required this.allowed,
    required this.paused,
    required this.revision,
  });

  final String localId;
  final String? sourceId;
  final List<SourceDevice> devices;
  final Set<SourceGroup> allowed;
  final Set<SourceGroup> paused;

  /// WebDAV ETag captured with this preview for a conditional write.
  final String? revision;
}
