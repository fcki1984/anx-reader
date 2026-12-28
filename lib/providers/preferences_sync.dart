import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'sync.dart';

export 'package:anx_reader/service/sync/v2/preference_sync.dart'
    show PreferenceIssue;

final preferenceIssuesProvider =
    FutureProvider.autoDispose<List<PreferenceIssue>>((ref) {
  ref.watch(syncV2ReportProvider);
  // Switching a service to cloud or device-only also changes which older
  // preference conflicts are relevant, even without a new sync report.
  void refresh() => ref.invalidateSelf();
  CloudServiceProfile.changes.addListener(refresh);
  ref.onDispose(() => CloudServiceProfile.changes.removeListener(refresh));
  return Sync().pendingPreferences();
});
