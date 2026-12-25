import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/page/settings_page/cloud_indexes.dart';
import 'package:anx_reader/page/settings_page/preference_sync.dart';
import 'package:anx_reader/page/settings_page/reading_sync.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/backup/backup_file_summary.dart';
import 'package:anx_reader/service/backup/backup_restore_service.dart';
import 'package:anx_reader/service/backup/library_backup.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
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

enum _BackupAction { importing, exporting }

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
    if (!hasToken) {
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
        content: Text(t.syncRemoveDeviceHint),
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
    ref.read(syncProvider.notifier).stopEventStream();
    Prefs().clearCloudSyncSession();
    SyncClientFactory.resetCurrentClient();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final backup = ref.watch(_backupAction);
    final syncing = ref.watch(syncProvider.select((s) => s.isSyncing));
    final enabled = Prefs().cloudSyncEnabled;
    final serverLabel = cloudAccountLabel(Prefs());
    final hasToken =
        (Prefs().cloudSyncConfig['token']?.toString().isNotEmpty ?? false);
    final counts = Prefs().syncAiApiKeys
        ? ref.watch(providerSyncCountsProvider).asData?.value
        : null;

    return settingsSections(
      sections: [
        SettingsSection(
          title: const Text('Anx Cloud'),
          tiles: [
            SettingsTile.switchTile(
              title: const Text('Anx Cloud'),
              description: Text(
                serverLabel ?? t.settingsAdvancedHttpProxyNotConfigured,
              ),
              leading: const Icon(Icons.cloud_sync_outlined),
              initialValue: enabled,
              onToggle: _toggleCloudSync,
            ),
            SettingsTile.navigation(
              title: Text(hasToken ? serverLabel ?? 'Anx Cloud' : 'Anx Cloud'),
              description: Text(
                hasToken
                    ? 'ID: ${Prefs().cloudSyncConfig['deviceId'] ?? ''}'
                    : t.settingsAdvancedHttpProxyNotConfigured,
              ),
              leading: const Icon(Icons.dns_outlined),
              onPressed: (context) async {
                final ok = await showAnxCloudLoginDialog(context, ref);
                if (ok && mounted) setState(() {});
              },
            ),
            if (hasToken)
              SettingsTile.navigation(
                title: Text(t.syncRemoveDevice),
                leading: const Icon(Icons.logout_outlined),
                onPressed: (_) => _signOutCloud(),
              ),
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
            SettingsTile.navigation(
              title: Text(t.restoreBackup),
              leading: const Icon(Icons.restore),
              enabled: backup == null,
              onPressed: (_) => ref
                  .read(syncProvider.notifier)
                  .showBackupManagementDialog(context),
            ),
          ],
        ),
        SettingsSection(
          title: Text(t.syncV2SectionTitle),
          tiles: [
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
            SettingsTile.switchTile(
              title: Text(t.syncV2GeneralSettingsTitle),
              description: Text(t.syncV2GeneralSettingsSubtitle),
              leading: const Icon(Icons.tune),
              initialValue: Prefs().syncGeneralSettings,
              enabled: enabled,
              onToggle: (bool value) {
                setState(() {
                  Prefs().syncGeneralSettings = value;
                  if (!value) Prefs().syncAiApiKeys = false;
                });
              },
            ),
            SettingsTile.switchTile(
              title: Text(t.syncV2IncludeApiKeysTitle),
              description: Text([
                t.syncV2IncludeApiKeysSubtitle,
                if (counts != null)
                  t.syncProviderCounts(counts.remote, counts.added),
              ].join('\n')),
              leading: const Icon(Icons.key_outlined),
              initialValue: Prefs().syncAiApiKeys,
              enabled: enabled && Prefs().syncGeneralSettings,
              onToggle: (bool value) {
                setState(() => Prefs().syncAiApiKeys = value);
              },
            ),
            SettingsTile.switchTile(
              title: Text(t.syncV2AppearanceSettingsTitle),
              description: Text(t.syncV2AppearanceSettingsSubtitle),
              leading: const Icon(Icons.format_size),
              initialValue: Prefs().syncAppearanceSettings,
              enabled: enabled,
              onToggle: (bool value) {
                setState(() => Prefs().syncAppearanceSettings = value);
              },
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
            SettingsTile.navigation(
              title: Text(t.exportAndImportImport),
              leading: const Icon(Icons.cloud_download),
              enabled: backup == null,
              description:
                  backup == _BackupAction.importing ? Text(t.importing) : null,
              onPressed: (_) => _backup(_BackupAction.importing),
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _backup(_BackupAction action) async {
    if (!mounted || !taskPageVisible(context)) return;
    final active = ref.read(_backupAction.notifier);
    if (active.state != null) return;
    active.state = action;
    final t = L10n.of(context);
    Directory? job;
    try {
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
          !taskPageVisible(context) ||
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
      if (!mounted || !taskPageVisible(context)) return;
      final ready = await runBackupStep(context, t.importing, () async {
        job = await (await getAnxTempDir()).createTemp('anx-import-');
        await compute(extractZipFile, {
          'zipFilePath': filePath,
          'destinationPath': job!.path,
        });
      });
      if (!ready || !mounted || !taskPageVisible(context)) return;
      final confirmed = await DatabaseSyncManager.confirmRestore(
          context, path.join(job!.path, 'databases', 'app_database.db'),
          full: true);
      if (!mounted || !confirmed || !taskPageVisible(context)) return;
      int? skipped;
      await runBackupStep(
          context,
          t.importing,
          () => Sync().restoreLibrary(() async {
                skipped = await restoreLibraryBackup(job!);
              }));
      if (navigatorKey.currentContext == null) return;
      final message = switch (skipped) {
        null => t.importUnreadablePreferences,
        0 => t.importSuccessRestartApp,
        final int count => t.importSkippedPreferences(count),
      };
      AnxToast.show(message, duration: skipped == 0 ? 2000 : 5000);
    } catch (e) {
      AnxLog.warning('Backup ${action.name} failed (${e.runtimeType})');
      if (navigatorKey.currentContext != null) {
        AnxToast.show(action == _BackupAction.exporting
            ? t.backupExportFailed
            : t.importFailed(e.toString()));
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
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) {
        Future<void> testServer() async {
          final url = urlController.text.trim();
          if (!CloudSyncClient.isValidServerUrl(url)) {
            setDialogState(() {
              statusOk = false;
              statusText = 'Please enter a valid http(s):// server URL.';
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
              statusOk = info.status == 'ok';
              statusText = info.configured
                  ? 'Anx Cloud v${info.version} (${info.libraryId.substring(0, info.libraryId.length.clamp(0, 8))})'
                  : 'Server reachable, but password not initialized yet.';
            });
          } catch (e) {
            if (!ctx.mounted) return;
            setDialogState(() {
              statusOk = false;
              statusText = e.toString();
            });
          } finally {
            if (ctx.mounted) setDialogState(() => busy = false);
          }
        }

        Future<void> connect() async {
          final url = urlController.text.trim();
          final password = passwordController.text;
          final devName = deviceNameController.text.trim();
          if (!CloudSyncClient.isValidServerUrl(url)) {
            setDialogState(() {
              statusOk = false;
              statusText = 'Please enter a valid http(s):// server URL.';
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
          try {
            final notifier = ref.read(syncProvider.notifier);
            final existingId = await notifier.getLocalDeviceId();
            final res = await CloudSyncClient.loginDevice(
              url: url,
              password: password,
              deviceId: existingId,
              deviceName: devName.isEmpty ? AnxPlatform.type.name : devName,
              platform: AnxPlatform.type.name,
            );
            passwordController.clear();
            if (devName.isNotEmpty) {
              await notifier.setLocalDeviceName(devName);
            }
            Prefs().saveCloudSyncConfig(
              url: res.baseUrl,
              deviceId: res.deviceId,
              token: res.token,
              libraryId: res.libraryId,
            );
            Prefs().saveCloudSyncEnabled(true);
            SyncClientFactory.initializeCurrentClient();
            if (ctx.mounted) Navigator.pop(ctx, true);
          } catch (e) {
            if (!ctx.mounted) return;
            setDialogState(() {
              statusOk = false;
              statusText = e is CloudAuthRevokedException
                  ? t.syncV2ErrorAccess
                  : e.toString();
            });
          } finally {
            if (ctx.mounted) setDialogState(() => busy = false);
          }
        }

        return AlertDialog(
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
                  : Text(t.commonSave),
            ),
          ],
        );
      },
    ),
  );

  urlController.dispose();
  passwordController.dispose();
  deviceNameController.dispose();

  if (loggedIn == true) {
    final notifier = ref.read(syncProvider.notifier);
    await notifier.startEventStream();
    await notifier.syncData(
      SyncDirection.both,
      null,
      trigger: SyncTrigger.manual,
    );
    return true;
  }
  return false;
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
