import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/widgets/bookshelf/settings_source_tile.dart';
import 'package:anx_reader/widgets/bookshelf/legacy_sync_permissions.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/page/settings_page/cloud_indexes.dart';
import 'package:anx_reader/page/settings_page/reading_sync.dart';
import 'package:anx_reader/page/settings_page/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'dart:convert';
import 'dart:io';

import 'package:url_launcher/url_launcher.dart';

import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/backup/backup_file_summary.dart';
import 'package:anx_reader/service/backup/backup_restore_service.dart';
import 'package:anx_reader/service/backup/library_backup.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/widgets/bookshelf/sync_diagnostics_sheet.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/save_file_to_download.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/sync_test_helper.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/widgets/settings/settings_title.dart';
import 'package:anx_reader/widgets/settings/webdav_switch.dart';
import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:anx_reader/utils/task_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';

enum _BackupAction { importing, exporting }

final _backupAction = StateProvider<_BackupAction?>((ref) => null);

class SyncSetting extends ConsumerStatefulWidget {
  const SyncSetting({super.key});

  @override
  ConsumerState<SyncSetting> createState() => _SyncSettingState();
}

class _SyncSettingState extends ConsumerState<SyncSetting> {
  Future<void> _migrate(bool useLocal) async {
    final t = L10n.of(context);
    if (useLocal &&
        await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                        title: Text(t.syncKeepLocal),
                        content: Text(t.syncKeepLocalHint),
                        actions: [
                          TextButton(
                              onPressed: () => Navigator.pop(ctx, false),
                              child: Text(t.commonCancel)),
                          FilledButton(
                              onPressed: () => Navigator.pop(ctx, true),
                              child: Text(t.syncKeepLocal))
                        ])) !=
            true) return;
    if (!mounted) return;
    try {
      await ref
          .read(syncProvider.notifier)
          .migrateLegacyLibrary(context, useLocal: useLocal);
    } catch (_) {
      if (mounted) AnxToast.show(t.commonFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final backup = ref.watch(_backupAction);
    final syncing = ref.watch(syncProvider.select((s) => s.isSyncing));
    final old = Prefs().webdavStatus &&
        ref
                .watch(syncV2ReportProvider)
                .asData
                ?.value
                ?.errors[SyncV2Module.library] ==
            SyncFailure.legacy;

    final counts = Prefs().syncAiApiKeys
        ? ref.watch(providerSyncCountsProvider).asData?.value
        : null;
    return settingsSections(
      sections: [
        SettingsSection(
          title: Text(L10n.of(context).settingsSyncWebdav),
          tiles: [
            webdavSwitch(context, setState, ref),
            if (old) ...[
              SettingsTile.navigation(
                  title: Text(t.syncImportOld),
                  leading: const Icon(Icons.archive_outlined),
                  onPressed: (_) => _migrate(false)),
              SettingsTile.navigation(
                  title: Text(t.syncKeepLocal),
                  description: Text(t.syncKeepLocalHint),
                  onPressed: (_) => _migrate(true)),
            ],
            if (Prefs().syncAccountScope != null)
              CustomSettingsTile(
                  child:
                      LegacySyncPermissions(onResolved: () => setState(() {}))),
            SettingsTile.navigation(
                title: Text(L10n.of(context).settingsSyncWebdav),
                leading: const Icon(Icons.cloud),
                value: Text(syncAccountLabel(Prefs()) ??
                    L10n.of(context).settingsAdvancedHttpProxyNotConfigured),
                // enabled: Prefs().webdavStatus,
                onPressed: (context) async {
                  await showWebdavDialog(context);
                  if (mounted) setState(() {});
                }),
            CustomSettingsTile(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(40, 0, 20, 10),
                child: GestureDetector(
                  onTap: () async {
                    if (!await launchUrl(
                        Uri.parse('https://anx.anxcye.com/docs/sync/webdav'),
                        mode: LaunchMode.externalApplication)) {
                      if (context.mounted)
                        AnxToast.show(L10n.of(context).commonFailed);
                    }
                  },
                  child: Text(
                    L10n.of(context).settingsNarrateClickForHelp,
                    style: TextStyle(
                      color: Theme.of(context).primaryColor,
                      decoration: TextDecoration.underline,
                      fontSize: 14,
                    ),
                  ),
                ),
              ),
            ),
            SettingsTile.navigation(
                title: Text(L10n.of(context).settingsSyncWebdavSyncNow),
                leading: const Icon(Icons.sync_alt),
                enabled: Prefs().webdavStatus && !syncing,
                description: syncing ? Text(t.webdavSyncing) : null,
                onPressed: (_) => requestManualSync(ref)),
            SettingsTile.switchTile(
                title: Text(L10n.of(context).webdavOnlyWifi),
                leading: const Icon(Icons.wifi),
                initialValue: Prefs().onlySyncWhenWifi,
                onToggle: (bool value) {
                  setState(() {
                    Prefs().onlySyncWhenWifi = value;
                  });
                }),
            SettingsTile.switchTile(
                title: Text(L10n.of(context).settingsSyncCompletedToast),
                description: Text(L10n.of(context).syncCompletionHint),
                leading: const Icon(Icons.notifications),
                initialValue: Prefs().syncCompletedToast,
                onToggle: (bool value) {
                  setState(() {
                    Prefs().syncCompletedToast = value;
                  });
                }),
            SettingsTile.switchTile(
                title: Text(L10n.of(context).settingsSyncAutoSync),
                description: Text(L10n.of(context).syncAutoHint),
                leading: const Icon(Icons.sync),
                initialValue: Prefs().autoSync,
                enabled: Prefs().webdavStatus,
                onToggle: (bool value) {
                  setState(() {
                    Prefs().autoSync = value;
                  });
                }),
            SettingsTile.switchTile(
              title: Text(L10n.of(context).syncComicFilesTitle),
              description: Text(L10n.of(context).syncComicFilesHint),
              leading: const Icon(Icons.collections_bookmark_outlined),
              initialValue: Prefs().syncComicFiles,
              enabled: Prefs().webdavStatus,
              onToggle: (value) =>
                  setState(() => Prefs().syncComicFiles = value),
            ),
            SettingsTile.navigation(
                title: Text(L10n.of(context).restoreBackup),
                leading: const Icon(Icons.restore),
                enabled: backup == null,
                onPressed: (_) => ref
                    .read(syncProvider.notifier)
                    .showBackupManagementDialog(context))
          ],
        ),
        SettingsSection(
          title: Text(L10n.of(context).syncV2SectionTitle),
          tiles: [
            SettingsTile.navigation(
              title: Text(L10n.of(context).syncPreferenceTitle),
              description: Text(L10n.of(context).syncPreferenceAbout),
              leading: const Icon(Icons.tune),
              enabled: ReadingData.account != null,
              onPressed: (context) => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                      builder: (_) => const PreferenceSyncPage())),
            ),
            const CustomSettingsTile(child: SettingsSourceTile()),
            SettingsTile.navigation(
                title: Text(t.syncCheckFiles),
                leading: const Icon(Icons.fact_check_outlined),
                enabled: Prefs().webdavStatus,
                onPressed: (_) =>
                    ref.read(syncProvider.notifier).checkLibraryFiles()),
            SettingsTile.switchTile(
              title: Text(L10n.of(context).syncV2AiHistoryTitle),
              description: Text(L10n.of(context).syncV2AiHistorySubtitle),
              leading: const Icon(Icons.auto_awesome_outlined),
              initialValue: Prefs().syncAiHistory,
              enabled: Prefs().webdavStatus,
              onToggle: (bool value) {
                setState(() {
                  Prefs().syncAiHistory = value;
                });
              },
            ),
            SettingsTile.navigation(
              title: Text(L10n.of(context).vectorCloud),
              leading: const Icon(Icons.cloud_sync_outlined),
              onPressed: (context) => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                      builder: (_) => const CloudIndexesPage())),
            ),
            SettingsTile.switchTile(
              title: Text(L10n.of(context).syncV2GeneralSettingsTitle),
              description: Text(L10n.of(context).syncV2GeneralSettingsSubtitle),
              leading: const Icon(Icons.tune),
              initialValue: Prefs().syncGeneralSettings,
              enabled: Prefs().webdavStatus,
              onToggle: (bool value) {
                setState(() {
                  Prefs().syncGeneralSettings = value;
                  if (!value) {
                    Prefs().syncAiApiKeys = false;
                  }
                });
              },
            ),
            SettingsTile.switchTile(
              title: Text(L10n.of(context).syncV2IncludeApiKeysTitle),
              description: Text([
                L10n.of(context).syncV2IncludeApiKeysSubtitle,
                if (counts != null)
                  L10n.of(context)
                      .syncProviderCounts(counts.remote, counts.added),
              ].join('\n')),
              leading: const Icon(Icons.key_outlined),
              initialValue: Prefs().syncAiApiKeys,
              enabled: Prefs().webdavStatus && Prefs().syncGeneralSettings,
              onToggle: (bool value) {
                setState(() {
                  Prefs().syncAiApiKeys = value;
                });
              },
            ),
            SettingsTile.switchTile(
              title: Text(L10n.of(context).syncV2AppearanceSettingsTitle),
              description:
                  Text(L10n.of(context).syncV2AppearanceSettingsSubtitle),
              leading: const Icon(Icons.format_size),
              initialValue: Prefs().syncAppearanceSettings,
              enabled: Prefs().webdavStatus,
              onToggle: (bool value) {
                setState(() {
                  Prefs().syncAppearanceSettings = value;
                });
              },
            ),
            SettingsTile.navigation(
              title: Text(L10n.of(context).syncReadingData),
              description: Text(L10n.of(context).syncReadingAbout),
              leading: const Icon(Icons.library_books_outlined),
              enabled: ReadingData.account != null,
              onPressed: (context) => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                      builder: (_) => const ReadingSyncPage())),
            ),
            SettingsTile.navigation(
              title: Text(t.syncDeviceList),
              description: Text(t.syncV2DiagnosticsTitle),
              leading: const Icon(Icons.monitor_heart_outlined),
              enabled: Prefs().webdavStatus,
              onPressed: (context) {
                showSyncDiagnosticsSheet(context, ref);
              },
            ),
          ],
        ),
        SettingsSection(
          title: Text(L10n.of(context).exportAndImport),
          tiles: [
            SettingsTile.navigation(
                title: Text(L10n.of(context).exportAndImportExport),
                leading: const Icon(Icons.cloud_upload),
                enabled: backup == null,
                description: backup == _BackupAction.exporting
                    ? Text(t.exporting)
                    : null,
                onPressed: (_) => _backup(_BackupAction.exporting)),
            SettingsTile.navigation(
                title: Text(L10n.of(context).exportAndImportImport),
                leading: const Icon(Icons.cloud_download),
                enabled: backup == null,
                description: backup == _BackupAction.importing
                    ? Text(t.importing)
                    : null,
                onPressed: (_) => _backup(_BackupAction.importing)),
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

// If Back dismissed the dialog, finish the outstanding file operation
// without opening a new picker/confirmation or closing a newer route.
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

/// Resolve paths where the device preferences and plugins are available.
/// The worker only needs these specific files, never another Prefs instance.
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

Future<void> showWebdavDialog(BuildContext context) async {
  final title = L10n.of(context).settingsSyncWebdav;
  // final prefs = Prefs().saveWebdavInfo;
  final webdavInfo = Prefs().getSyncInfo(SyncProtocol.webdav);
  final webdavUrlController = TextEditingController(text: webdavInfo['url']);
  final webdavUsernameController =
      TextEditingController(text: webdavInfo['username']);
  final webdavPasswordController =
      TextEditingController(text: webdavInfo['password']);
  Widget buildTextField(String labelText, TextEditingController controller) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: TextField(
        obscureText: labelText == L10n.of(context).settingsSyncWebdavPassword
            ? true
            : false,
        controller: controller,
        decoration: InputDecoration(
          border: const OutlineInputBorder(),
          labelText: labelText,
        ),
      ),
    );
  }

  await showDialog<void>(
    context: context,
    builder: (context) {
      return SimpleDialog(
        title: Text(title),
        contentPadding: const EdgeInsets.all(20),
        children: [
          buildTextField(
              L10n.of(context).settingsSyncWebdavUrl, webdavUrlController),
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(
              L10n.of(context).settingsSyncWebdavUrlHint,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          buildTextField(L10n.of(context).settingsSyncWebdavUsername,
              webdavUsernameController),
          buildTextField(L10n.of(context).settingsSyncWebdavPassword,
              webdavPasswordController),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton.icon(
                onPressed: () => SyncTestHelper.handleFullTestConnection(
                  context,
                  protocol: SyncProtocol.webdav,
                  config: {
                    'url': webdavUrlController.text.trim(),
                    'username': webdavUsernameController.text,
                    'password': webdavPasswordController.text,
                  },
                ),
                icon: const Icon(Icons.wifi_find),
                label: Text(L10n.of(context).settingsSyncWebdavTestConnection),
              ),
              TextButton(
                onPressed: () {
                  webdavInfo['url'] = webdavUrlController.text.trim();
                  webdavInfo['username'] = webdavUsernameController.text;
                  webdavInfo['password'] = webdavPasswordController.text;
                  Prefs().setSyncInfo(SyncProtocol.webdav, webdavInfo);
                  SyncClientFactory.initializeCurrentClient();
                  Navigator.pop(context);
                },
                child: Text(L10n.of(context).commonSave),
              ),
            ],
          ),
        ],
      );
    },
  );
}
