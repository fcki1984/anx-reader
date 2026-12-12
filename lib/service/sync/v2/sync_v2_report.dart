import 'dart:convert';

import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';

enum SyncV2Module {
  library,
  aiHistory,
  bookMemory,
  settings,
  calibre,
  manifest,
  files
}

enum SyncV2Status { completed, failed, disabled, skipped }

/// Only the latest local result is retained. No raw errors, URLs or content.
class SyncV2Report {
  const SyncV2Report({
    required this.completedAt,
    required this.modules,
    this.booksMerged = 0,
    this.notesMerged = 0,
    this.readingTimeCellsUpdated = 0,
    this.remoteStateUploaded = false,
  });

  final DateTime completedAt;
  final Map<SyncV2Module, SyncV2Status> modules;
  final int booksMerged;
  final int notesMerged;
  final int readingTimeCellsUpdated;
  final bool remoteStateUploaded;

  Set<SyncV2Module> get failedModules => {
        for (final entry in modules.entries)
          if (entry.value == SyncV2Status.failed) entry.key,
      };
  bool get success => !modules.containsValue(SyncV2Status.failed);
  bool get partial => !success && modules.containsValue(SyncV2Status.completed);
  bool get published =>
      modules[SyncV2Module.manifest] == SyncV2Status.completed;

  static const _key = 'v2_latest_report';

  Future<void> save(SyncMetaStore store) => store.setKv(
        _key,
        jsonEncode({
          'completedAt': completedAt.toIso8601String(),
          'modules': {
            for (final e in modules.entries) e.key.name: e.value.name
          },
          'booksMerged': booksMerged,
          'notesMerged': notesMerged,
          'readingTimeCellsUpdated': readingTimeCellsUpdated,
          'remoteStateUploaded': remoteStateUploaded,
        }),
      );

  static Future<SyncV2Report?> load(SyncMetaStore store) async {
    final raw = await store.getKv(_key);
    if (raw == null) return null;
    try {
      final json = jsonDecode(raw) as Map;
      final states = json['modules'] as Map;
      return SyncV2Report(
        completedAt: DateTime.parse(json['completedAt']),
        modules: {
          for (final module in SyncV2Module.values)
            module:
                SyncV2Status.values.byName(states[module.name] ?? 'skipped'),
        },
        booksMerged: json['booksMerged'] as int,
        notesMerged: json['notesMerged'] as int,
        readingTimeCellsUpdated: json['readingTimeCellsUpdated'] as int,
        remoteStateUploaded: json['remoteStateUploaded'] as bool,
      );
    } catch (_) {
      // A broken local report must never block the next sync.
      return null;
    }
  }
}
