import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'sync.dart';

export 'package:anx_reader/service/sync/v2/preference_sync.dart'
    show PreferenceIssue;

final preferenceIssuesProvider =
    FutureProvider.autoDispose<List<PreferenceIssue>>((ref) {
  ref.watch(syncV2ReportProvider);
  return Sync().pendingPreferences();
});
