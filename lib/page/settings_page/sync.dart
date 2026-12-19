import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/page/settings_page/cloud_indexes.dart';
import 'package:anx_reader/page/settings_page/reading_sync.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'dart:convert';
import 'dart:io';

import 'package:url_launcher/url_launcher.dart';

import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/backup/backup_restore_service.dart';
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
import 'package:anx_reader/utils/webdav/test_webdav.dart';
import 'package:anx_reader/widgets/settings/settings_title.dart';
import 'package:anx_reader/widgets/settings/webdav_switch.dart';
import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:path/path.dart' as path;
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';

const String _prefsBackupFileName = 'anx_shared_prefs.json';

class SyncSetting extends ConsumerStatefulWidget {
  const SyncSetting({super.key});

  @override
  ConsumerState<SyncSetting> createState() => _SyncSettingState();
}

class _SyncSettingState extends ConsumerState<SyncSetting> {
  @override
  Widget build(BuildContext context) {
    final counts = Prefs().syncAiApiKeys && Prefs().syncV2Enabled
        ? ref.watch(providerSyncCountsProvider).asData?.value
        : null;
    return settingsSections(
      sections: [
        SettingsSection(
          title: Text(L10n.of(context).settingsSyncWebdav),
          tiles: [
            webdavSwitch(context, setState, ref),
            SettingsTile.navigation(
                title: Text(L10n.of(context).settingsSyncWebdav),
                leading: const Icon(Icons.cloud),
                value: Text(Prefs().getSyncInfo(SyncProtocol.webdav)['url'] ??
                    'Not set'),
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
                enabled: Prefs().webdavStatus,
                onPressed: (context) {
                  if (Prefs().syncV2Enabled) {
                    ref.read(syncProvider.notifier).syncData(
                          SyncDirection.both,
                          ref,
                          trigger: SyncTrigger.manual,
                        );
                  } else {
                    chooseDirection(ref);
                  }
                }),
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
                leading: const Icon(Icons.notifications),
                initialValue: Prefs().syncCompletedToast,
                onToggle: (bool value) {
                  setState(() {
                    Prefs().syncCompletedToast = value;
                  });
                }),
            SettingsTile.switchTile(
                title: Text(L10n.of(context).settingsSyncAutoSync),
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
                onPressed: (context) {
                  ref.read(syncProvider.notifier).showBackupManagementDialog();
                })
          ],
        ),
        SettingsSection(
          title: Text(L10n.of(context).syncV2SectionTitle),
          tiles: [
            SettingsTile.switchTile(
              title: Text(L10n.of(context).syncV2EnableTitle),
              description: Text(L10n.of(context).syncV2EnableSubtitle),
              leading: const Icon(Icons.hub_outlined),
              initialValue: Prefs().syncV2Enabled,
              enabled: Prefs().webdavStatus,
              onToggle: (bool value) {
                setState(() {
                  Prefs().syncV2Enabled = value;
                });
              },
            ),
            SettingsTile.switchTile(
              title: Text(L10n.of(context).syncV2CalibreBridgeTitle),
              description: Text(L10n.of(context).syncV2CalibreBridgeSubtitle),
              leading: const Icon(Icons.compare_arrows),
              initialValue: Prefs().syncCalibreBridgeEnabled,
              enabled: Prefs().webdavStatus && Prefs().syncV2Enabled,
              onToggle: (bool value) {
                setState(() {
                  Prefs().syncCalibreBridgeEnabled = value;
                });
              },
            ),
            SettingsTile.switchTile(
              title: Text(L10n.of(context).syncV2AiHistoryTitle),
              description: Text(L10n.of(context).syncV2AiHistorySubtitle),
              leading: const Icon(Icons.auto_awesome_outlined),
              initialValue: Prefs().syncAiHistory,
              enabled: Prefs().webdavStatus && Prefs().syncV2Enabled,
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
              enabled: Prefs().webdavStatus && Prefs().syncV2Enabled,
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
              enabled: Prefs().webdavStatus &&
                  Prefs().syncV2Enabled &&
                  Prefs().syncGeneralSettings,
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
              enabled: Prefs().webdavStatus && Prefs().syncV2Enabled,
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
              title: Text(L10n.of(context).syncV2DiagnosticsTitle),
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
                onPressed: (context) {
                  exportData(context);
                }),
            SettingsTile.navigation(
                title: Text(L10n.of(context).exportAndImportImport),
                leading: const Icon(Icons.cloud_download),
                onPressed: (context) {
                  importData();
                }),
          ],
        ),
      ],
    );
  }

  void _showDataDialog(String title) {
    Future.microtask(() {
      SmartDialog.show(
        builder: (BuildContext context) => SimpleDialog(
          title: Center(child: Text(title)),
          children: const [
            Center(
              child: CircularProgressIndicator(),
            ),
          ],
        ),
      );
    });
  }

  Future<void> exportData(BuildContext context) async {
    AnxLog.info('exportData: start');
    if (!mounted) return;

    _showDataDialog(L10n.of(context).exporting);

    final File prefsBackupFile = await _createPrefsBackupFile();

    RootIsolateToken token = RootIsolateToken.instance!;
    String? snapshot;
    late final String zipPath;
    try {
      snapshot = await DBHelper.prepareUploadSnapshot();
      zipPath = await compute(createZipFile, {
        'token': token,
        'prefsBackupFilePath': prefsBackupFile.path,
        'snapshot': snapshot,
      });
    } catch (e) {
      AnxToast.show(L10n.of(navigatorKey.currentContext!)
          .importFailed(e.runtimeType.toString()));
      return;
    } finally {
      SmartDialog.dismiss();
      if (snapshot != null && await File(snapshot).exists())
        await File(snapshot).delete();
    }
    final file = File(zipPath);
    if (await file.exists()) {
      // SaveFileDialogParams params = SaveFileDialogParams(
      //   sourceFilePath: file.path,
      //   mimeTypesFilter: ['application/zip'],
      // );
      // final filePath = await FlutterFileDialog.saveFile(params: params);
      String fileName =
          'AnxReader-Backup-${DateTime.now().year}-${DateTime.now().month}-${DateTime.now().day}-v3.zip';

      String? filePath = await saveFileToDownload(
          sourceFilePath: file.path,
          fileName: fileName,
          mimeType: 'application/zip');

      await file.delete();

      if (filePath != null) {
        AnxLog.info('Backup export completed');
        AnxToast.show(L10n.of(navigatorKey.currentContext!).exportTo(filePath));
      } else {
        AnxLog.info('exportData: Cancelled');
        AnxToast.show(L10n.of(navigatorKey.currentContext!).commonCanceled);
      }
    }
  }

  Future<void> importData() async {
    AnxLog.info('importData: start');
    if (!mounted) return;

    FilePickerResult? result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );

    if (result == null) {
      return;
    }

    String? filePath = result.files.single.path;
    if (filePath == null) {
      AnxLog.info('importData: cannot get file path');
      AnxToast.show(
          L10n.of(navigatorKey.currentContext!).importCannotGetFilePath);
      return;
    }

    File zipFile = File(filePath);
    if (!await zipFile.exists()) {
      AnxLog.info('importData: zip file not found');
      AnxToast.show(
          L10n.of(navigatorKey.currentContext!).importCannotGetFilePath);
      return;
    }
    _showDataDialog(L10n.of(navigatorKey.currentContext!).importing);

    Directory cacheDir = await getAnxTempDir();
    var showingProgress = true;
    String extractPath = path.join(
      cacheDir.path,
      'anx_reader_import_${DateTime.now().millisecondsSinceEpoch}',
    );

    try {
      await Directory(extractPath).create(recursive: true);

      await compute(extractZipFile, {
        'zipFilePath': zipFile.path,
        'destinationPath': extractPath,
      });

      final String docPath = await getAnxDocumentsPath();
      final Directory dbDir = await getAnxDataBasesDir();

      await SmartDialog.dismiss();
      showingProgress = false;
      if (!await DatabaseSyncManager.confirmRestore(
          path.join(extractPath, 'databases', 'app_database.db'),
          full: true)) return;
      _showDataDialog(L10n.of(navigatorKey.currentContext!).importing);
      showingProgress = true;
      await Sync()
          .restoreLibrary(() => BackupRestoreService.restoreFromExtractedDir(
                extractedDir: Directory(extractPath),
                documentsDir: Directory(docPath),
                databasesDir: dbDir,
                closeDatabase: () => DBHelper.close(),
                openAndVerifyDatabase: () async {
                  final db = await DBHelper().initDB();
                  await db.rawQuery('SELECT COUNT(*) FROM tb_books');
                },
                restorePrefs: (dirPath) async {
                  await _restorePrefsFromBackup(dirPath);
                },
              ));

      AnxLog.info('importData: import success');
      AnxToast.show(
          L10n.of(navigatorKey.currentContext!).importSuccessRestartApp);
    } catch (e) {
      AnxLog.severe('importData: error while unzipping or restoring files: $e');
      AnxToast.show(
          L10n.of(navigatorKey.currentContext!).importFailed(e.toString()));
    } finally {
      if (showingProgress) SmartDialog.dismiss();
      final extractDir = Directory(extractPath);
      if (await extractDir.exists()) {
        await extractDir.delete(recursive: true);
      }
    }
  }
}

Future<String> createZipFile(Map<String, dynamic> params) async {
  RootIsolateToken token = params['token'];
  final String prefsBackupFilePath = params['prefsBackupFilePath'];
  final File prefsBackupFile = File(prefsBackupFilePath);
  BackgroundIsolateBinaryMessenger.ensureInitialized(token);
  final date =
      '${DateTime.now().year}-${DateTime.now().month}-${DateTime.now().day}';
  final zipPath = '${(await getAnxTempDir()).path}/AnxReader-Backup-$date.zip';
  final docPath = await getAnxDocumentsPath();
  final directoryList = [
    getFileDir(path: docPath),
    getCoverDir(path: docPath),
    getFontDir(path: docPath),
    getBgimgDir(path: docPath),
    // databases is added explicitly below to avoid duplicating it in the zip.
    prefsBackupFile,
  ];

  final encoder = ZipFileEncoder();
  encoder.create(zipPath);

  await encoder.addFile(
      File(params['snapshot'] as String), 'databases/app_database.db');
  if (!AnxPlatform.isOhos) {
    final dbDir = await getAnxDataBasesDir();
    await for (final file in dbDir.list(recursive: true, followLinks: false)) {
      final name = path.basename(file.path);
      if (file is! File ||
          name.startsWith('sync_meta.db') ||
          name.startsWith('app_database.db')) continue;
      final relative = path.relative(file.path, from: dbDir.path);
      await encoder.addFile(
          file, 'databases/${path.posix.joinAll(path.split(relative))}');
    }
  }

  for (final dir in directoryList) {
    if (dir is Directory) {
      await encoder.addDirectory(dir);
    } else if (dir is File) {
      await encoder.addFile(dir);
    }
  }
  await encoder.close();
  if (await prefsBackupFile.exists()) {
    await prefsBackupFile.delete();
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

Future<File> _createPrefsBackupFile() async {
  final Directory tempDir = await getAnxTempDir();
  final File backupFile = File('${tempDir.path}/$_prefsBackupFileName');
  final Map<String, dynamic> prefsMap = await Prefs().buildPrefsBackupMap();
  await backupFile.writeAsString(jsonEncode(prefsMap));
  return backupFile;
}

Future<bool> _restorePrefsFromBackup(String extractPath) async {
  final File backupFile = File('$extractPath/$_prefsBackupFileName');
  if (!await backupFile.exists()) {
    return false;
  }
  try {
    final dynamic decoded = jsonDecode(await backupFile.readAsString());
    if (decoded is Map<String, dynamic>) {
      await Prefs().applyPrefsBackupMap(decoded);
      return true;
    }
    AnxLog.info('importData: prefs backup has unexpected format');
  } catch (e) {
    AnxLog.info('importData: failed to restore prefs backup: $e');
  }
  return false;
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
