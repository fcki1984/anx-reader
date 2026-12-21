import 'preference_groups.dart';

/// Legacy settings that can follow a source device independently.
enum SourceGroup { general, models, translation, appearance }

class SourceDevice {
  const SourceDevice({
    required this.id,
    required this.name,
    required this.uploadedAt,
    required this.values,
    required this.supported,
    this.preferenceCounts = const {},
    this.preferenceRevision,
    this.comparison = const {},
    this.unavailable = const {},
  });

  final String id;
  final String name;
  final DateTime? uploadedAt;

  /// A flat preference backup without credentials or per-key sync metadata.
  final Map<String, dynamic> values;
  final bool supported;

  /// For independently authorized groups, never expose raw settings,
  /// private prompts, credentials, or book identifiers to the chooser.
  final Map<PreferenceGroup, int> preferenceCounts;
  final String? preferenceRevision;

  /// Only displayable values, never paths, provider IDs or prompts.
  final Map<PreferenceGroup, Map<String, dynamic>> comparison;
  final Map<PreferenceGroup, Set<String>> unavailable;
}

class SettingsSourceView {
  SettingsSourceView({
    required this.localId,
    required this.sourceId,
    required this.devices,
    required this.allowed,
    required this.paused,
    required this.revision,
    this.preferenceGroups = const {},
    this.followed = const {},
    this.accountScope,
    this.grants = const {},
  });

  final String localId;
  final String? sourceId;
  final List<SourceDevice> devices;
  final Set<SourceGroup> allowed;
  final Set<SourceGroup> paused;
  final String? accountScope;
  final Set<Enum> grants;
  final Set<PreferenceGroup> preferenceGroups;
  final Set<PreferenceGroup> followed;

  /// Keep the preview identity used by the sync provider. Nothing is written
  /// until the source, permission snapshot and candidate are rechecked.
  Set<PreferenceGroup>? _selection;
  Set<PreferenceGroup> get selectedFollowing => _selection ?? followed;

  void selectFollowing(Set<PreferenceGroup> groups) {
    if (!preferenceGroups.containsAll(groups)) {
      throw StateError('Settings permissions changed');
    }
    _selection = Set.unmodifiable(groups);
  }

  /// WebDAV ETag captured with this preview for a conditional write.
  final String? revision;
}
