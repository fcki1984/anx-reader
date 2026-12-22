import 'dart:io';

import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';

import 'sync_meta_store.dart';

/// Only during account bootstrap. Directory discovery never downloads or
/// modifies a legacy database, even if an old client keeps updating it.
class LegacyLibrary implements Exception {
  const LegacyLibrary(this.file);
  final String file;
  static const _decision = 'library.bootstrap.v2';
  static const _pending = 'library.bootstrap.pending';

  static Future<String?> pending(SyncMetaStore store) => store.getKv(_pending);

  static Future<void> check(SyncClientBase client, SyncMetaStore store) async {
    if (await store.getKv(_decision) != null) return;
    if (await store.getKv('v2_last_published_manifest') == null) {
      final blocked = await pending(store);
      final entries = await client.safeReadDir('anx');
      final versions = <int>[];
      for (final entry in entries) {
        final match =
            RegExp(r'^database([1-9][0-9]*)\.db$').firstMatch(entry.name ?? '');
        if (match != null && entry.isDir != true) {
          final version = int.tryParse(match[1]!);
          if (version != null) versions.add(version);
        }
      }
      if ((versions.isNotEmpty || blocked != null) &&
          !await _hasLibrary(client)) {
        if (versions.isEmpty) throw LegacyLibrary(blocked!);
        versions.sort();
        final file = 'database${versions.last}.db';
        await store.setKv(_pending, file);
        throw LegacyLibrary(file);
      }
    }
    await accept(store);
  }

  static Future<bool> _hasLibrary(SyncClientBase client) async {
    const dir = 'anx/sync_v2/devices';
    if (!await client.isExist(dir)) return false;
    for (final entry in await client.readDir(dir)) {
      final id = entry.name ?? '';
      if (entry.isDir != true || !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(id))
        continue;
      if (await client.isExist('$dir/$id/manifest.json') ||
          await client.isExist('$dir/$id/state.json')) {
        return true;
      }
    }
    return false;
  }

  static Future<void> accept(SyncMetaStore store) async {
    await store.setKv(_decision, '1');
    await store.setKv(_pending, null);
  }

  /// Preview and restore the exact same staged bytes. Cancel, account change
  /// or a competing v2 publisher must leave the original installation usable.
  static Future<bool> migrate(SyncClientBase client, SyncMetaStore store,
      {required bool Function() current,
      required Future<bool> Function(String) preview,
      required Future<void> Function(String) restore,
      required bool useLocal}) async {
    final name = await pending(store);
    if (name == null ||
        !RegExp(r'^database[1-9][0-9]*\.db$').hasMatch(name) ||
        !current()) {
      throw StateError('Migration expired');
    }
    if (await _hasLibrary(client)) {
      throw const SyncPreconditionFailedException('anx/sync_v2');
    }
    if (!useLocal) {
      final dir = await (await getAnxTempDir()).createTemp('anx-migrate-');
      try {
        final stage = File('${dir.path}/library.db');
        await client.downloadFile('anx/$name', stage.path);
        final validation = await DatabaseSyncManager.validateDatabaseFile(
            stage.path,
            detached: true);
        if (!validation.isValid) throw const FormatException('Invalid library');
        if (!current() || !await preview(stage.path)) return false;
        if (!current() || await _hasLibrary(client) || !current()) {
          throw const SyncPreconditionFailedException('anx/sync_v2');
        }
        await restore(stage.path);
      } finally {
        await dir.delete(recursive: true);
      }
    }
    if (!current()) throw StateError('Migration expired');
    await accept(store);
    return true;
  }
}
