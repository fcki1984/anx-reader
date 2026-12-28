import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/v2/deletion_review.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/service/sync/v2/sync_book_change.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:dio/dio.dart';

enum SyncV2Module {
  library,
  aiHistory,
  vectors,
  settings,
  manifest,
  roles,
  skills,
  chapters,
  replacements,
  corrections,
  memories,
  glossaries,
  files
}

enum SyncV2Status { completed, failed, disabled, skipped }

enum SyncFailure {
  network,
  access,
  server,
  conflict,
  data,
  storage,
  legacy,
  removed,
  unsupported,
  unknown;

  static SyncFailure classify(Object error) {
    if (error is CloudServiceException) {
      return switch (error.statusCode) {
        401 || 403 => access,
        409 => conflict,
        null => network,
        _ => server,
      };
    }
    if (error is CloudAuthRevokedException) return access;
    if (error is UnsupportedError) return unsupported;
    if (error is SocketException || error is HandshakeException) return network;
    if (error is CloudFileMissing) return data;
    if (error is FileSystemException) return storage;
    if (error is LibraryChangedDuringSync ||
        error is ThoughtChangedDuringSync ||
        error is DeletionReviewRequired) {
      return conflict;
    }
    if (error is FormatException || error is TypeError) return data;
    if (error is DioException) {
      return switch (error.response?.statusCode) {
        401 || 403 => access,
        409 || 412 => conflict,
        404 => data,
        null => network,
        _ => server,
      };
    }
    return unknown;
  }
}

class VectorSummary {
  int sent = 0,
      received = 0,
      skipped = 0,
      failed = 0,
      bytes = 0,
      built = 0,
      removed = 0;
  bool blocked = false, paused = false;
  Map<String, Object> toJson() => {
        'sent': sent,
        'received': received,
        'skipped': skipped,
        'failed': failed,
        'bytes': bytes,
        'blocked': blocked,
        'paused': paused,
      };
  static VectorSummary? decode(Object? value) {
    if (value is! Map) return null;
    return VectorSummary()
      ..sent = value['sent'] as int
      ..received = value['received'] as int
      ..skipped = value['skipped'] as int
      ..failed = value['failed'] as int
      ..bytes = value['bytes'] as int
      ..blocked = value['blocked'] == true
      ..paused = value['paused'] == true;
  }
}

String indexSize(int bytes) => bytes < 1024
    ? '$bytes B'
    : bytes < 1048576
        ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
        : '${(bytes / 1048576).toStringAsFixed(2)} MiB';

String vectorSummary(L10n l, VectorSummary stats) => [
      if (stats.blocked) l.vectorWaiting,
      if (stats.paused) l.vectorPaused,
      l.vectorSummary(stats.failed, stats.received, stats.sent,
          indexSize(stats.bytes), stats.skipped),
    ].join('\n');

/// Only categorized errors and verified changes are kept locally.
class SyncV2Report {
  const SyncV2Report({
    required this.completedAt,
    required this.modules,
    this.trigger,
    this.vectors,
    this.errors = const {},
    this.sourceMissing = 0,
    this.failedDevices = const {},
    this.failedFiles = const {},
    this.uploaded = const {},
    this.applied = const {},
    this.changes = const [],
    this.booksMerged = 0,
    this.notesMerged = 0,
    this.readingTimeCellsUpdated = 0,
    this.remoteStateUploaded = false,
  });

  final DateTime completedAt;
  final Map<SyncV2Module, SyncV2Status> modules;
  final SyncTrigger? trigger;
  final VectorSummary? vectors;
  final Map<SyncV2Module, SyncFailure> errors;
  final int sourceMissing;
  final Map<String, SyncFailure> failedDevices;
  final Map<String, SyncFailure> failedFiles;
  final Set<SyncV2Module> uploaded;
  final Set<SyncV2Module> applied;
  final List<SyncBookChange> changes;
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

  Future<void> save(SyncMetaStore store) => store.saveReport(jsonEncode({
        'completedAt': completedAt.toIso8601String(),
        'modules': {for (final e in modules.entries) e.key.name: e.value.name},
        if (trigger != null) 'trigger': trigger!.name,
        'errors': {for (final e in errors.entries) e.key.name: e.value.name},
        if (sourceMissing > 0) 'sourceMissing': sourceMissing,
        'failedDevices': {
          for (final e in failedDevices.entries) e.key: e.value.name
        },
        'failedFiles': {
          for (final e in failedFiles.entries) e.key: e.value.name
        },
        'uploaded': [for (final module in uploaded) module.name],
        'applied': [for (final module in applied) module.name],
        'changes': changes,
        if (vectors != null) 'vectors': vectors!.toJson(),
        'booksMerged': booksMerged,
        'notesMerged': notesMerged,
        'readingTimeCellsUpdated': readingTimeCellsUpdated,
        'remoteStateUploaded': remoteStateUploaded,
      }));

  static Future<SyncV2Report?> load(SyncMetaStore store) async =>
      _decode(await store.getKv(SyncMetaStore.latestReportKey));

  static Future<List<SyncV2Report>> history(SyncMetaStore store) async =>
      (await store.reportHistory())
          .map(_decode)
          .whereType<SyncV2Report>()
          .toList();

  static SyncV2Report? _decode(String? raw) {
    if (raw == null) return null;
    try {
      final json = jsonDecode(raw) as Map;
      final states = json['modules'] as Map;
      final errors = json['errors'] as Map? ?? {};
      Map<String, SyncFailure> failures(String name) => {
            for (final item in (json[name] as Map? ?? {}).entries)
              if (item.key is String && item.value is String)
                item.key as String:
                    SyncFailure.values.byName(item.value as String),
          };
      Set<SyncV2Module> directions(String name) => {
            for (final m in SyncV2Module.values)
              if ((json[name] as List?)?.contains(m.name) == true) m,
          };
      return SyncV2Report(
        completedAt: DateTime.parse(json['completedAt']),
        modules: {
          for (final module in SyncV2Module.values)
            module:
                SyncV2Status.values.byName(states[module.name] ?? 'skipped'),
        },
        trigger: json['trigger'] == null
            ? null
            : SyncTrigger.values.byName(json['trigger']),
        errors: {
          for (final m in SyncV2Module.values)
            if (errors[m.name] != null)
              m: SyncFailure.values.byName(errors[m.name]),
        },
        sourceMissing: json['sourceMissing'] as int? ?? 0,
        failedDevices: failures('failedDevices'),
        failedFiles: failures('failedFiles'),
        vectors: VectorSummary.decode(json['vectors']),
        uploaded: directions('uploaded'),
        applied: directions('applied'),
        changes: [
          for (final item in json['changes'] as List? ?? const [])
            SyncBookChange.fromJson(item as Map),
        ],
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
