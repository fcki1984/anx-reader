import 'dart:convert';
import 'package:anx_reader/page/settings_page/saved_libraries.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/cloud/library_copy.dart';
import 'package:anx_reader/page/settings_page/library_copy_picker.dart';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/page/settings_page/cloud_services.dart';
import 'package:anx_reader/page/settings_page/cloud_indexes.dart';
import 'package:anx_reader/page/settings_page/preference_sync.dart';
import 'package:anx_reader/page/settings_page/reading_sync.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/backup/backup_file_summary.dart';
import 'package:anx_reader/service/backup/backup_restore_service.dart';
import 'package:anx_reader/service/backup/library_backup.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/save_file_to_download.dart';
import 'package:anx_reader/utils/task_page.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/bookshelf/sync_diagnostics_sheet.dart';
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/widgets/settings/settings_title.dart';
import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;

enum _BackupAction { importing, exporting, database }

final _backupAction = StateProvider<_BackupAction?>((ref) => null);

String? cloudAccountLabel(Prefs prefs) {
  final url = prefs.cloudServerUrl;
  if (url.isEmpty) return null;
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return url;
  return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
}

class SyncSetting extends ConsumerStatefulWidget {
  const SyncSetting({super.key});

  @override
  ConsumerState<SyncSetting> createState() => _SyncSettingState();
}

class _SyncSettingState extends ConsumerState<SyncSetting> {
  Future<void> _toggleCloudSync(bool value) async {
    if (!value) {
      Prefs().saveCloudSyncEnabled(false);
      ref.read(syncProvider.notifier).stopEventStream();
      SyncClientFactory.initializeCurrentClient();
      if (mounted) setState(() {});
      return;
    }

    final config = Prefs().cloudSyncConfig;
    final hasToken = (config['token']?.toString().isNotEmpty ?? false) &&
        CloudSyncClient.isValidServerUrl(config['url']?.toString() ?? '');
    if (!hasToken || !LibraryWorkspace.owns(config)) {
      final loggedIn = await showAnxCloudLoginDialog(context, ref);
      if (loggedIn && mounted) setState(() {});
      return;
    }

    Prefs().saveCloudSyncEnabled(true);
    SyncClientFactory.initializeCurrentClient();
    if (mounted) setState(() {});
    await ref.read(syncProvider.notifier).startEventStream();
    await ref
        .read(syncProvider.notifier)
        .syncData(SyncDirection.both, ref, trigger: SyncTrigger.manual);
  }

  Future<void> _signOutCloud() async {
    final t = L10n.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Anx Cloud'),
        content: Text(t.cloudSignOutHint),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t.commonConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (!LibraryWorkspace.beginChange(
        busy: ref.read(syncProvider.notifier).busyWithLibrary)) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.webdavSyncing)));
      return;
    }
    try {
      ref.read(syncProvider.notifier).stopEventStream();
      final config = Prefs().cloudSyncConfig;
      var revoked = false;
      final client = CloudSyncClient(
          baseUrl: config['url'],
          token: config['token'],
          deviceId: config['deviceId'],
          libraryId: config['libraryId'],
          generation: config['generation']);
      try {
        await client.logout().timeout(const Duration(seconds: 8));
        revoked = true;
      } on CloudAuthRevokedException {
        revoked = true;
      } catch (_) {
        // The token may still exist remotely. Never claim a successful revoke.
      } finally {
        client.close();
      }
      await Prefs().clearCloudSyncSession();
      SyncClientFactory.resetCurrentClient();
      LibraryWorkspace.revokePending = !revoked;
      await LibraryWorkspace.scheduleLocal();
    } finally {
      LibraryWorkspace.finishChange();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final backup = ref.watch(_backupAction);
    final syncing = LibraryWorkspace.cloud &&
        ref.watch(syncProvider.select((s) => s.isSyncing));
    final revoked =
        LibraryWorkspace.cloud && ref.watch(cloudAuthRevokedProvider);
    final enabled = Prefs().cloudSyncEnabled && !revoked;
    final serverLabel = cloudAccountLabel(Prefs());
    final cloud = LibraryWorkspace.cloud;
    final hasToken = cloud &&
        LibraryWorkspace.owns(Prefs().cloudSyncConfig) &&
        (Prefs().cloudSyncConfig['token']?.toString().isNotEmpty ?? false);
    if (LibraryWorkspace.switching) {
      return Center(
          child: Padding(
              padding: const EdgeInsets.all(28), child: Text(t.cloudReopen)));
    }
    return settingsSections(
      sections: [
        SettingsSection(
          title: Text(cloud ? t.cloudCurrent : t.cloudLocal),
          tiles: [
            if (hasToken && !revoked)
              SettingsTile.switchTile(
                title: Text(serverLabel ?? 'Anx Cloud'),
                description: Text(enabled ? t.cloudConnected : t.cloudPaused),
                leading: const Icon(Icons.cloud_sync_outlined),
                initialValue: enabled,
                onToggle: _toggleCloudSync,
              ),
            SettingsTile.navigation(
              title: Text(cloud ? t.cloudChange : t.cloudConnect),
              description: Text(revoked ? t.cloudAccessLost : t.cloudSeparate),
              leading:
                  Icon(revoked ? Icons.cloud_off_outlined : Icons.dns_outlined),
              enabled: !syncing && backup == null,
              onPressed: (context) async {
                final ok = await showAnxCloudLoginDialog(context, ref);
                if (ok && mounted) setState(() {});
              },
            ),
            SettingsTile.navigation(
              title: Text(t.cloudCopies),
              description: Text(t.cloudCopiesHelp),
              leading: const Icon(Icons.cloud_download_outlined),
              enabled: !syncing && backup == null,
              onPressed: (ctx) async {
                final messenger = ScaffoldMessenger.of(context);
                final selected = await Navigator.push<String>(
                    context,
                    MaterialPageRoute(
                        builder: (_) => SavedLibrariesPage(
                            load: LibraryWorkspace.savedLibraries,
                            current: LibraryWorkspace.scope,
                            clean: enabled
                                ? ref
                                    .read(syncProvider.notifier)
                                    .cleanVerifiedBooks
                                : null)));
                if (selected == null || !mounted) return;
                final sync = ref.read(syncProvider.notifier);
                if (!LibraryWorkspace.beginChange(busy: sync.busyWithLibrary)) {
                  messenger
                      .showSnackBar(SnackBar(content: Text(t.webdavSyncing)));
                  return;
                }
                try {
                  await LibraryWorkspace.scheduleOffline(selected);
                  sync.stopEventStream();
                  SyncClientFactory.resetCurrentClient();
                  if (mounted) setState(() {});
                } catch (_) {
                  if (mounted && messenger.mounted) {
                    messenger
                        .showSnackBar(SnackBar(content: Text(t.commonFailed)));
                  }
                } finally {
                  LibraryWorkspace.finishChange();
                }
              },
            ),
            if (cloud)
              SettingsTile.navigation(
                title: Text(t.cloudReturnLocal),
                description: Text(t.cloudPaused),
                enabled: !syncing && backup == null,
                leading: const Icon(Icons.phone_android_outlined),
                onPressed: (context) async {
                  if (!LibraryWorkspace.beginChange(
                      busy: ref.read(syncProvider.notifier).busyWithLibrary)) {
                    ScaffoldMessenger.of(context)
                        .showSnackBar(SnackBar(content: Text(t.webdavSyncing)));
                    return;
                  }
                  try {
                    await LibraryWorkspace.scheduleLocal();
                    SyncClientFactory.resetCurrentClient();
                  } finally {
                    LibraryWorkspace.finishChange();
                  }
                  if (mounted) {
                    ref.read(syncProvider.notifier).stopEventStream();
                    setState(() {});
                  }
                },
              ),
            if (hasToken)
              SettingsTile.navigation(
                title: Text(t.cloudSignOut),
                enabled: !syncing && backup == null,
                leading: const Icon(Icons.logout_outlined),
                onPressed: (_) => _signOutCloud(),
              ),
            if (cloud) ...[
              SettingsTile.navigation(
                title: Text(t.settingsSyncWebdavSyncNow),
                leading: const Icon(Icons.sync_alt),
                enabled: enabled && !syncing,
                description: syncing ? Text(t.webdavSyncing) : null,
                onPressed: (_) => requestManualSync(ref),
              ),
              SettingsTile.switchTile(
                title: Text(t.webdavOnlyWifi),
                leading: const Icon(Icons.wifi),
                initialValue: Prefs().onlySyncWhenWifi,
                onToggle: (bool value) {
                  setState(() => Prefs().onlySyncWhenWifi = value);
                },
              ),
              SettingsTile.switchTile(
                title: Text(t.settingsSyncCompletedToast),
                description: Text(t.syncCompletionHint),
                leading: const Icon(Icons.notifications),
                initialValue: Prefs().syncCompletedToast,
                onToggle: (bool value) {
                  setState(() => Prefs().syncCompletedToast = value);
                },
              ),
              SettingsTile.switchTile(
                title: Text(t.settingsSyncAutoSync),
                description: Text(t.syncAutoHint),
                leading: const Icon(Icons.sync),
                initialValue: Prefs().autoSync,
                enabled: enabled,
                onToggle: (bool value) {
                  setState(() => Prefs().autoSync = value);
                  if (value && enabled) {
                    ref.read(syncProvider.notifier).startEventStream();
                  } else {
                    ref.read(syncProvider.notifier).stopEventStream();
                  }
                },
              ),
              SettingsTile.switchTile(
                title: Text(t.syncComicFilesTitle),
                description: Text(t.syncComicFilesHint),
                leading: const Icon(Icons.collections_bookmark_outlined),
                initialValue: Prefs().syncComicFiles,
                enabled: enabled,
                onToggle: (value) =>
                    setState(() => Prefs().syncComicFiles = value),
              ),
            ],
            if (!cloud)
              SettingsTile.navigation(
                title: Text(t.restoreBackup),
                leading: const Icon(Icons.restore),
                enabled: backup == null,
                onPressed: (_) => _backup(_BackupAction.database),
              ),
          ],
        ),
        if (cloud)
          SettingsSection(
            title: Text(t.syncV2SectionTitle),
            tiles: [
              SettingsTile.navigation(
                title: Text(t.cloudServicesTitle),
                description: ListenableBuilder(
                  listenable: CloudServiceProfile.changes,
                  builder: (context, _) => Text(cloudServicesSummary(t)),
                ),
                leading: const Icon(Icons.cloud_queue),
                onPressed: (context) async {
                  await Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (_) => const CloudServicesPage(),
                  ));
                  if (mounted) setState(() {});
                },
              ),
              SettingsTile.navigation(
                title: Text(t.syncPreferenceTitle),
                description: Text(t.syncPreferenceAbout),
                leading: const Icon(Icons.tune),
                enabled: ReadingData.account != null,
                onPressed: (context) => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const PreferenceSyncPage(),
                  ),
                ),
              ),
              SettingsTile.navigation(
                title: Text(t.syncCheckFiles),
                leading: const Icon(Icons.fact_check_outlined),
                enabled: enabled,
                onPressed: (_) =>
                    ref.read(syncProvider.notifier).checkLibraryFiles(),
              ),
              SettingsTile.switchTile(
                title: Text(t.syncV2AiHistoryTitle),
                description: Text(t.syncV2AiHistorySubtitle),
                leading: const Icon(Icons.auto_awesome_outlined),
                initialValue: Prefs().syncAiHistory,
                enabled: enabled,
                onToggle: (bool value) {
                  setState(() => Prefs().syncAiHistory = value);
                },
              ),
              SettingsTile.navigation(
                title: Text(t.vectorCloud),
                leading: const Icon(Icons.cloud_sync_outlined),
                onPressed: (context) => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const CloudIndexesPage(),
                  ),
                ),
              ),
              SettingsTile.navigation(
                title: Text(t.syncReadingData),
                description: Text(t.syncReadingAbout),
                leading: const Icon(Icons.library_books_outlined),
                enabled: ReadingData.account != null,
                onPressed: (context) => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const ReadingSyncPage(),
                  ),
                ),
              ),
              SettingsTile.navigation(
                title: Text(t.syncDeviceList),
                description: Text(t.syncV2DiagnosticsTitle),
                leading: const Icon(Icons.monitor_heart_outlined),
                enabled: enabled,
                onPressed: (context) => showSyncDiagnosticsSheet(context, ref),
              ),
            ],
          ),
        SettingsSection(
          title: Text(t.exportAndImport),
          tiles: [
            SettingsTile.navigation(
              title: Text(t.exportAndImportExport),
              leading: const Icon(Icons.cloud_upload),
              enabled: backup == null,
              description:
                  backup == _BackupAction.exporting ? Text(t.exporting) : null,
              onPressed: (_) => _backup(_BackupAction.exporting),
            ),
            if (!cloud)
              SettingsTile.navigation(
                title: Text(t.exportAndImportImport),
                leading: const Icon(Icons.cloud_download),
                enabled: backup == null,
                description: backup == _BackupAction.importing
                    ? Text(t.importing)
                    : null,
                onPressed: (_) => _backup(_BackupAction.importing),
              ),
          ],
        ),
      ],
    );
  }

  bool get _canRestore =>
      taskPageVisible(context) &&
      !LibraryWorkspace.cloud &&
      !LibraryWorkspace.transferBlocked;

  Future<void> _showBackupManagementDialog(L10n t) async {
    final sync = ref.read(syncProvider.notifier);
    while (mounted && _canRestore) {
      final backups = await sync.getAvailableBackups();
      if (!mounted || !_canRestore) return;
      final selected = await showDialog<String>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text(t.databaseBackupManagement),
          scrollable: true,
          content: SizedBox(
            width: double.maxFinite,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(t.availableBackups),
                const SizedBox(height: 12),
                if (backups.isEmpty)
                  Text(t.noBackupsAvailable)
                else
                  SizedBox(
                    height: 200,
                    child: ListView.builder(
                      itemCount: backups.length,
                      itemBuilder: (_, index) {
                        final backup = backups[index];
                        final timestamp = path
                            .basenameWithoutExtension(backup)
                            .replaceFirst('backup_database_', '');
                        return ListTile(
                          title: Text(timestamp),
                          trailing: ElevatedButton(
                            onPressed: () {
                              if (taskPageVisible(dialog)) {
                                Navigator.pop(dialog, backup);
                              }
                            },
                            child: Text(t.restore),
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: Text(t.commonCancel),
            ),
          ],
        ),
      );
      if (selected == null || !mounted || !_canRestore) return;
      final confirmed =
          await DatabaseSyncManager.confirmRestore(context, selected);
      if (!mounted || !_canRestore) return;
      if (!confirmed) continue;
      await runBackupStep(context, t.importing,
          () => sync.restoreDatabaseBackup(selected));
      if (mounted && _canRestore) AnxToast.show(t.restoreSuccess);
      return;
    }
  }

  Future<void> _backup(_BackupAction action) async {
    if (!mounted || !taskPageVisible(context)) return;
    if (action != _BackupAction.exporting && !_canRestore) return;
    final active = ref.read(_backupAction.notifier);
    if (active.state != null) return;
    active.state = action;
    final t = L10n.of(context);
    Directory? job;
    try {
      if (action == _BackupAction.database) {
        await _showBackupManagementDialog(t);
        return;
      }
      if (action == _BackupAction.exporting) {
        final summary = await BackupFileSummary.read(
            await DBHelper().database, await getAnxDocumentDir());
        if (!mounted || !taskPageVisible(context)) return;
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(t.exportAndImportExport),
            scrollable: true,
            content: Text('${t.backupExportScope}\n\n${summary.describe(t)}'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(t.commonCancel),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(t.exportAndImportExport),
              ),
            ],
          ),
        );
        if (!mounted || !taskPageVisible(context) || confirmed != true) return;
        late String zipPath;
        final ready = await runBackupStep(context, t.exporting, () async {
          job = await (await getAnxTempDir()).createTemp('anx-export-');
          zipPath = await createLibraryBackup(job!);
        });
        if (!ready || !mounted || !taskPageVisible(context)) return;
        final now = DateTime.now();
        final filePath = await saveFileToDownload(
            sourceFilePath: zipPath,
            fileName:
                'AnxReader-Backup-${now.year}-${now.month}-${now.day}-v3.zip',
            mimeType: 'application/zip');
        if (navigatorKey.currentContext != null) {
          AnxToast.show(
              filePath == null ? t.commonCanceled : t.exportTo(filePath));
        }
        return;
      }

      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['zip'],
      );
      if (!mounted ||
          !_canRestore ||
          result == null ||
          result.files.isEmpty) {
        return;
      }
      final filePath = result.files.single.path;
      if (filePath == null || !await File(filePath).exists()) {
        if (mounted && taskPageVisible(context)) {
          AnxToast.show(t.importCannotGetFilePath);
        }
        return;
      }
      if (!mounted || !_canRestore) return;
      final ready = await runBackupStep(context, t.importing, () async {
        job = await (await getAnxTempDir()).createTemp('anx-import-');
        await compute(extractZipFile, {
          'zipFilePath': filePath,
          'destinationPath': job!.path,
        });
      });
      if (!ready || !mounted || !_canRestore) return;
      final confirmed = await DatabaseSyncManager.confirmRestore(
          context, path.join(job!.path, 'databases', 'app_database.db'),
          full: true);
      if (!confirmed || !mounted || !_canRestore) return;
      final sync = ref.read(syncProvider.notifier);
      int? skipped;
      await runBackupStep(
          context,
          t.importing,
          () => sync.restoreLibrary(() async {
                skipped = await restoreLibraryBackup(job!);
              }));
      if (!mounted || !_canRestore || navigatorKey.currentContext == null) return;
      final message = switch (skipped) {
        null => t.importUnreadablePreferences,
        0 => t.importSuccessRestartApp,
        final int count => t.importSkippedPreferences(count),
      };
      AnxToast.show(message, duration: skipped == 0 ? 2000 : 5000);
    } catch (e) {
      AnxLog.warning('Backup ${action.name} failed (${e.runtimeType})');
      if (navigatorKey.currentContext != null &&
          (action == _BackupAction.exporting || (mounted && _canRestore))) {
        AnxToast.show(e is LibraryRestoreUnavailable
            ? t.restoreBusy
            : switch (action) {
                _BackupAction.exporting => t.backupExportFailed,
                _BackupAction.database => t.commonFailed,
                _BackupAction.importing => t.importFailed(e.toString()),
              });
      }
    } finally {
      try {
        await job?.delete(recursive: true);
      } on FileSystemException catch (error) {
        AnxLog.warning(
            'Cannot clear backup staging directory (${error.runtimeType})');
      } finally {
        if (active.mounted) active.state = null;
      }
    }
  }
}

/// Interactive Anx Cloud sign-in dialog. Exchanges server URL + master password
/// once for a revocable per-device Bearer token and discards the password.
Future<bool> showAnxCloudLoginDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  final t = L10n.of(context);
  final existing = Prefs().cloudSyncConfig;
  final urlController =
      TextEditingController(text: existing['url']?.toString() ?? '');
  final passwordController = TextEditingController();
  final deviceNameController = TextEditingController(
    text: await ref.read(syncProvider.notifier).getLocalDeviceName(),
  );
  if (!context.mounted) return false;

  String? statusText;
  var statusOk = false;
  var busy = false;

  final loggedIn = await showDialog<bool>(
    barrierDismissible: false,
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) {
        Future<void> testServer() async {
          final url = urlController.text.trim();
          if (!CloudSyncClient.isValidServerUrl(url)) {
            setDialogState(() {
              statusOk = false;
              statusText = t.cloudInvalidAddress;
            });
            return;
          }
          setDialogState(() {
            busy = true;
            statusText = null;
          });
          try {
            final info = await CloudSyncClient.checkHealth(url);
            if (!ctx.mounted) return;
            setDialogState(() {
              statusOk = info.configured && info.status == 'ok';
              statusText = info.configured
                  ? 'Anx Cloud v${info.version}'
                  : t.cloudNotReady;
            });
          } catch (e) {
            if (!ctx.mounted) return;
            setDialogState(() {
              statusOk = false;
              statusText = t.webdavConnectionFailed;
            });
          } finally {
            if (ctx.mounted) setDialogState(() => busy = false);
          }
        }

        Future<void> connect() async {
          final url = urlController.text.trim();
          if (busy) return;
          final password = passwordController.text;
          final devName = deviceNameController.text.trim();
          if (!CloudSyncClient.isValidServerUrl(url)) {
            setDialogState(() {
              statusOk = false;
              statusText = t.cloudInvalidAddress;
            });
            return;
          }
          if (devName.length > 80) {
            setDialogState(() {
              statusOk = false;
              statusText = t.cloudDeviceNameLength;
            });
            return;
          }
          if (password.isEmpty) {
            setDialogState(() {
              statusOk = false;
              statusText = t.settingsSyncWebdavPassword;
            });
            return;
          }
          setDialogState(() {
            busy = true;
            statusText = null;
          });
          final sync = ref.read(syncProvider.notifier);
          if (!LibraryWorkspace.beginChange(busy: sync.busyWithLibrary)) {
            setDialogState(() {
              busy = false;
              statusOk = false;
              statusText = t.webdavSyncing;
            });
            return;
          }
          try {
            if (AnxPlatform.isAndroid &&
                await const MethodChannel('com.anxcye.anx_reader/library')
                        .invokeMethod<bool>('supportsIsolatedWebView') !=
                    true) {
              if (ctx.mounted)
                setDialogState(() {
                  statusOk = false;
                  statusText = t.cloudWebViewUpdate;
                });
              return;
            }
            final preview = await CloudSyncClient.previewLibrary(
                url: url, password: password);
            if (!ctx.mounted) return;
            final books = (preview['sampleTitles'] as List)
                .whereType<String>()
                .join(' · ');
            final size =
                ((preview['fileBytes'] as int) / 1048576).toStringAsFixed(1);
            final accepted = await showDialog<String>(
              context: ctx,
              builder: (confirm) => AlertDialog(
                scrollable: true,
                title: Text(t.cloudPreview),
                content: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(url, style: Theme.of(confirm).textTheme.titleMedium),
                      const SizedBox(height: 12),
                      Text(
                          '${t.cloudBooks} ${preview['bookCount']} · $size MB'),
                      if (books.isNotEmpty)
                        Text(books,
                            maxLines: 3, overflow: TextOverflow.ellipsis),
                      Text('${t.syncV2DeviceNameTitle} · $devName'),
                      const SizedBox(height: 18),
                      Text(t.cloudSeparate),
                    ]),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(confirm),
                      child: Text(t.commonCancel)),
                  if (!LibraryWorkspace.cloud &&
                      preview['supportsBookCopy'] == true)
                    TextButton(
                        onPressed: () => Navigator.pop(confirm, 'choose'),
                        child: Text(t.cloudChoose)),
                  FilledButton(
                      onPressed: () => Navigator.pop(confirm, 'open'),
                      child: Text(t.cloudOpenNext)),
                ],
              ),
            );
            if (!ctx.mounted || accepted == null) return;
            LibraryCopy? plan;
            Set<String>? selected;
            if (accepted == 'choose') {
              // The ordinary sign-in preview stays small even for large libraries.
              final catalog = await CloudSyncClient.previewLibrary(
                  url: url, password: password, copyCatalog: true);
              if (catalog['libraryId'] != preview['libraryId'] ||
                  catalog['generation'] != preview['generation']) {
                throw StateError('Cloud library changed');
              }
              plan = await LibraryCopy.preview(await DBHelper().database,
                  await getAnxDocumentsPath(), {...catalog, 'url': url});
              if (!ctx.mounted) return;
              selected = await Navigator.of(ctx).push<Set<String>>(
                  MaterialPageRoute(
                      fullscreenDialog: true,
                      builder: (_) => LibraryCopyPicker(
                          items: plan!.items, destination: url)));
              if (!ctx.mounted || selected == null || selected.isEmpty) return;
            }
            if (sync.busyWithLibrary) {
              setDialogState(() {
                statusOk = false;
                statusText = t.webdavSyncing;
              });
              return;
            }
            final res = await CloudSyncClient.loginDevice(
              url: url,
              password: password,
              preview: preview,
              deviceId: await LibraryWorkspace.deviceId(),
              deviceName: devName.isEmpty ? AnxPlatform.type.name : devName,
              platform: AnxPlatform.type.name,
            );
            if (!ctx.mounted) return;
            passwordController.clear();
            if (plan != null && selected != null) {
              final client = CloudSyncClient(
                  baseUrl: res.baseUrl,
                  token: res.token,
                  deviceId: res.deviceId,
                  libraryId: res.libraryId,
                  generation: res.generation);
              try {
                final total = selected.length;
                void progress(int count) {
                  if (ctx.mounted) {
                    setDialogState(() {
                      statusOk = true;
                      statusText = '${t.cloudCopySending} · $count / $total';
                    });
                  }
                }

                progress(0);
                final result =
                    await plan.copy(client, selected, progress: progress);
                if (!ctx.mounted) return;
                await showDialog<void>(
                    context: ctx,
                    builder: (c) => AlertDialog(
                            scrollable: true,
                            title: Text(t.cloudChoose),
                            content: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                      '${t.cloudCopyDone} · ${result.copied.length}'),
                                  if (result.skipped.isNotEmpty) ...[
                                    Text(
                                        '${t.cloudCopySkipped} · ${result.skipped.length}'),
                                    Text(result.skipped.join('、'))
                                  ],
                                  if (result.failed.isNotEmpty) ...[
                                    Text(
                                        '${t.cloudCopyFailed} · ${result.failed.length}',
                                        style: TextStyle(
                                            color:
                                                Theme.of(c).colorScheme.error)),
                                    Text(result.failed.join('、')),
                                    Text(t.cloudCopyRetry)
                                  ],
                                  const SizedBox(height: 8),
                                  Text(t.cloudSeparate),
                                ]),
                            actions: [
                              FilledButton(
                                  onPressed: () => Navigator.pop(c),
                                  child: Text(t.commonOk))
                            ]));
              } finally {
                client.close();
              }
            }
            await LibraryWorkspace.scheduleCloud(res.config,
                deviceName: devName.isEmpty ? AnxPlatform.type.name : devName);
            SyncClientFactory.resetCurrentClient();
            if (ctx.mounted) ref.read(syncProvider.notifier).stopEventStream();
            if (ctx.mounted) Navigator.pop(ctx, true);
          } catch (e) {
            if (!ctx.mounted) return;
            setDialogState(() {
              statusOk = false;
              statusText = e is CloudAuthRevokedException
                  ? t.syncV2ErrorAccess
                  : t.webdavConnectionFailed;
            });
          } finally {
            LibraryWorkspace.finishChange();
            if (ctx.mounted) setDialogState(() => busy = false);
          }
        }

        return PopScope(
            canPop: !busy,
            child: AlertDialog(
              title: const Text('Anx Cloud'),
              scrollable: true,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: urlController,
                    enabled: !busy,
                    keyboardType: TextInputType.url,
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      labelText: t.settingsSyncWebdavUrl,
                      hintText: 'https://read.example.com',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: deviceNameController,
                    enabled: !busy,
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      labelText: t.syncV2DeviceNameTitle,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: passwordController,
                    enabled: !busy,
                    obscureText: true,
                    onSubmitted: (_) => connect(),
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      labelText: t.settingsSyncWebdavPassword,
                    ),
                  ),
                  if (statusText != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      statusText!,
                      style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                            color: statusOk
                                ? Theme.of(ctx).colorScheme.primary
                                : Theme.of(ctx).colorScheme.error,
                          ),
                    ),
                  ],
                ],
              ),
              actions: [
                TextButton.icon(
                  onPressed: busy ? null : testServer,
                  icon: const Icon(Icons.wifi_find),
                  label: Text(t.settingsSyncWebdavTestConnection),
                ),
                TextButton(
                  onPressed: busy ? null : () => Navigator.pop(ctx, false),
                  child: Text(t.commonCancel),
                ),
                FilledButton(
                  onPressed: busy ? null : connect,
                  child: busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(t.cloudPreview),
                ),
              ],
            ));
      },
    ),
  );

  urlController.dispose();
  passwordController.dispose();
  deviceNameController.dispose();

  return loggedIn == true;
}

Future<bool> runBackupStep(
    BuildContext context, String title, Future<void> Function() work) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final progress = DialogRoute<void>(
    context: context,
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (context) => SimpleDialog(
      title: Center(child: Text(title)),
      children: [
        if (!MediaQuery.disableAnimationsOf(context))
          const Center(child: CircularProgressIndicator()),
      ],
    ),
  );
  navigator.push(progress);
  try {
    await work();
    return progress.isCurrent;
  } finally {
    if (navigator.mounted && progress.isActive) {
      navigator.removeRoute(progress);
    }
  }
}

Future<String> createLibraryBackup(Directory job) async {
  final prefs = File(path.join(job.path, libraryPreferencesFile));
  await prefs
      .writeAsString(jsonEncode(await Prefs().buildLibraryBackupPrefsMap()));
  final snapshot = File(await DBHelper.prepareUploadSnapshot());
  try {
    return await compute(_createZipFile, (
      folder: job.path,
      documents: await getAnxDocumentsPath(),
      databases: AnxPlatform.isOhos ? null : await getAnxDataBasesPath(),
      snapshot: snapshot.path,
    ));
  } finally {
    if (await snapshot.exists()) await snapshot.delete();
    if (await prefs.exists()) await prefs.delete();
  }
}

Future<String> _createZipFile(
    ({
      String folder,
      String documents,
      String? databases,
      String snapshot
    }) params) async {
  final zipPath = path.join(params.folder, 'AnxReader-Backup.zip');
  final encoder = ZipFileEncoder()..create(zipPath);
  try {
    await encoder.addFile(File(params.snapshot), 'databases/app_database.db');
    if (params.databases != null) {
      final dbDir = Directory(params.databases!);
      await for (final file
          in dbDir.list(recursive: true, followLinks: false)) {
        final name = path.basename(file.path);
        if (file is! File ||
            name.startsWith('sync_meta.db') ||
            name.startsWith('app_database.db')) {
          continue;
        }
        final relative = path.relative(file.path, from: dbDir.path);
        await encoder.addFile(
            file, 'databases/${path.posix.joinAll(path.split(relative))}');
      }
    }
    for (final name in BackupRestoreService.documentSubdirs) {
      final dir = Directory(path.join(params.documents, name));
      if (await dir.exists()) {
        await encoder.addDirectory(dir,
            followLinks: false,
            filter: (entry, _) => entry.path.endsWith('.part')
                ? ZipFileOperation.skip
                : ZipFileOperation.include);
      }
    }
    await encoder.addFile(
        File(path.join(params.folder, libraryPreferencesFile)),
        libraryPreferencesFile);
  } finally {
    await encoder.close();
  }
  return zipPath;
}

Future<void> extractZipFile(Map<String, String> params) async {
  final zipFilePath = params['zipFilePath']!;
  final destinationPath = params['destinationPath']!;

  await extractZipSafely(
    zipFilePath: zipFilePath,
    destinationPath: destinationPath,
  );
}
