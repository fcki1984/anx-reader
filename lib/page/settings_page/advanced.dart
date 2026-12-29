import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/md5_statistics.dart';
import 'package:anx_reader/page/settings_page/search_engines.dart';
import 'package:anx_reader/page/settings_page/certificate_trust_page.dart';
import 'package:anx_reader/page/settings_page/subpage/chapter_split_rules_page.dart';
import 'package:anx_reader/page/settings_page/subpage/log_page.dart';
import 'package:anx_reader/page/changelog_screen.dart';
import 'package:anx_reader/page/onboarding_screen.dart';
import 'package:anx_reader/service/initialization_check.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/network/http_proxy_overrides.dart';
import 'package:anx_reader/utils/app_version.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_route.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/widgets/settings/settings_title.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class AdvancedSetting extends StatefulWidget {
  const AdvancedSetting({super.key});

  @override
  State<AdvancedSetting> createState() => _AdvancedSettingState();
}

class _AdvancedSettingState extends State<AdvancedSetting> {
  MD5Statistics? _md5Stats;
  bool _isCalculating = false;
  double _progress = 0.0;
  String _currentFile = '';

  @override
  void initState() {
    super.initState();
    _loadMd5Statistics();
  }

  Future<void> _loadMd5Statistics() async {
    final stats = await MD5Service.getMd5Statistics();
    if (!mounted) return;
    setState(() {
      _md5Stats = stats;
    });
  }

  @override
  Widget build(BuildContext context) {
    final proxy = AnxHttpProxyOverrides.normalizedHost(Prefs().httpProxyHost);
    return settingsSections(
      sections: [
        SettingsSection(
          title: Text(L10n.of(context).eBookProcess),
          tiles: [
            SettingsTile.navigation(
              leading: const Icon(Icons.auto_stories_outlined),
              title: Text(L10n.of(context).chapterSplitting),
              onPressed: (_) {
                Navigator.of(context).push(
                  settingsRoute(const ChapterSplitRulesPage(),
                      context: context),
                );
              },
            ),
          ],
        ),
        SettingsSection(
          title: Text(L10n.of(context).settingsAdvancedLog),
          tiles: [
            SettingsTile.switchTile(
              title: Text(L10n.of(context).settingsAdvancedClearLogWhenStart),
              description: Text(L10n.of(context).logClearStartHint),
              leading: const Icon(Icons.delete_forever_outlined),
              initialValue: Prefs().clearLogWhenStart,
              onToggle: (value) {
                Prefs().saveClearLogWhenStart(value);
                setState(() {});
              },
            ),
            SettingsTile.navigation(
                leading: const Icon(Icons.bug_report),
                title: Text(L10n.of(context).settingsAdvancedLog),
                onPressed: onLogPressed),
          ],
        ),
        SettingsSection(
          title: Text(L10n.of(context).md5Management),
          tiles: [
            if (_md5Stats != null)
              SettingsTile(
                leading: const Icon(Icons.fingerprint),
                title: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(L10n.of(context).md5Statistics),
                    const SizedBox(height: 4),
                    Text(
                      L10n.of(context).md5TotalBooks(_md5Stats!.totalBooks),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    Text(
                      L10n.of(context).md5BooksWithMd5(_md5Stats!.booksWithMd5),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    Text(
                      L10n.of(context)
                          .md5BooksWithoutMd5(_md5Stats!.booksWithoutMd5),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    Text(
                      L10n.of(context)
                          .md5LocalFiles(_md5Stats!.localFilesCount),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    Text(
                      L10n.of(context).md5LocalFilesWithoutMd5(
                          _md5Stats!.localFilesWithoutMd5),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            if (_isCalculating)
              SettingsTile(
                title: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(L10n.of(context).md5Calculating),
                    const SizedBox(height: 8),
                    LinearProgressIndicator(value: _progress),
                    const SizedBox(height: 4),
                    Text(
                      '${(_progress * 100).toStringAsFixed(1)}% - $_currentFile',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
                leading: const Icon(Icons.calculate),
              )
            else
              SettingsTile.navigation(
                title: Text(L10n.of(context).md5CalculateMissing),
                leading: const Icon(Icons.calculate),
                onPressed: (_) => _calculateMd5(context),
                description: _md5Stats?.localFilesWithoutMd5 == 0
                    ? Text(L10n.of(context).md5NoCalculationNeeded)
                    : null,
                enabled: (_md5Stats?.localFilesWithoutMd5 ?? 0) > 0,
              ),
          ],
        ),
        if (AnxPlatform.isAndroid || AnxPlatform.isWindows)
          SettingsSection(
            title: Text(L10n.of(context).settingsAdvancedJavascript),
            tiles: [
              SettingsTile.switchTile(
                title: Text(L10n.of(context).epubScriptsSession),
                description: Text(L10n.of(context).epubScriptsHint),
                leading: const Icon(Icons.code),
                initialValue: Prefs().epubIsolatedExercises,
                onToggle: (value) => setState(() {
                  Prefs().epubIsolatedExercises = value;
                }),
              ),
            ],
          ),
        SettingsSection(
          title: Text(L10n.of(context).settingsAdvancedNetwork),
          tiles: [
            SettingsTile.switchTile(
              title: Text(L10n.of(context).settingsAdvancedHttpProxyEnabled),
              description: Text(L10n.of(context).httpProxyScope),
              leading: const Icon(Icons.wifi_tethering),
              initialValue: Prefs().httpProxyEnabled,
              onToggle: (value) {
                Prefs().httpProxyEnabled = value;
                setState(() {});
              },
            ),
            SettingsTile.navigation(
              title: Text(L10n.of(context).certificateTrustTitle),
              description: Text(L10n.of(context).certificateTrustDescription),
              leading: const Icon(Icons.security),
              onPressed: (_) {
                Navigator.of(context).push(settingsRoute(
                    const CertificateTrustPage(),
                    context: context));
              },
            ),
            SettingsTile.navigation(
              title: Text(L10n.of(context).settingsAdvancedHttpProxyConfig),
              leading: const Icon(Icons.http),
              value: Text(proxy == null
                  ? L10n.of(context).settingsAdvancedHttpProxyNotConfigured
                  : "${proxy.split('@').last}:${Prefs().httpProxyPort}"),
              onPressed: _showHttpProxyDialog,
            ),
          ],
        ),
        SettingsSection(
          title: Text(L10n.of(context).searchManageEngines),
          tiles: [
            SettingsTile.navigation(
              leading: const Icon(Icons.search),
              title: Text(L10n.of(context).searchManageEngines),
              onPressed: (_) {
                Navigator.of(context).push(
                  settingsRoute(const SearchEnginesSetting(), context: context),
                );
              },
            ),
          ],
        ),
        SettingsSection(
          title: Text(L10n.of(context).hints),
          tiles: [
            SettingsTile.navigation(
              title: Text(L10n.of(context).showAllHintsAgain),
              leading: const Icon(Icons.lightbulb_outline),
              onPressed: (_) {
                Prefs().resetHints();
                AnxToast.show(L10n.of(context).allHintsWillBeShownAgain);
              },
            ),
            SettingsTile.navigation(
              title: Text(L10n.of(context).viewChangelog),
              leading: const Icon(Icons.update),
              onPressed: showChangelog,
            ),
            SettingsTile.navigation(
              title: Text(L10n.of(context).viewOnboarding),
              leading: const Icon(Icons.menu_book_outlined),
              onPressed: _showOnboarding,
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _calculateMd5(BuildContext context) async {
    if (_isCalculating || (_md5Stats?.localFilesWithoutMd5 ?? 0) == 0) return;

    final confirmed = await showDialog<bool>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(L10n.of(context).md5CalculateConfirmTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(L10n.of(context).md5CalculateConfirmContent),
            const SizedBox(height: 8),
            if (_md5Stats!.localFilesWithoutMd5 < _md5Stats!.booksWithoutMd5)
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.primary.withAlpha(30),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Row(
                  children: [
                    Icon(Icons.info_outline,
                        color: Theme.of(context).colorScheme.primary, size: 16),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        L10n.of(context).md5MissingFilesTip,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(L10n.of(context).commonCancel),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(L10n.of(context).commonConfirm),
          ),
        ],
      ),
    );

    if (!mounted || confirmed != true) return;

    setState(() {
      _isCalculating = true;
      _progress = 0.0;
      _currentFile = '';
    });

    try {
      final booksToCalculate = await bookDao.getBooksWithoutMd5();

      final result = await MD5Service.batchCalculateMd5(
        booksToCalculate,
        onProgress: (current, total, currentFile) {
          if (!mounted) return;
          setState(() {
            _progress = current / total;
            _currentFile = currentFile;
          });
        },
      );

      await _loadMd5Statistics();
      if (!mounted) return;
      setState(() {
        _isCalculating = false;
        _progress = 0.0;
        _currentFile = '';
      });

      if (context.mounted) {
        showDialog(
          context: context,
          animationStyle: MediaQuery.disableAnimationsOf(context)
              ? AnimationStyle.noAnimation
              : null,
          builder: (context) => AlertDialog(
            scrollable: true,
            title: Text(L10n.of(context).md5CalculationComplete),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(L10n.of(context)
                    .md5CalculationResultCalculated(result.calculated)),
                Text(L10n.of(context)
                    .md5CalculationResultSkipped(result.skipped)),
                Text(
                    L10n.of(context).md5CalculationResultFailed(result.failed)),
                if (result.missingFiles.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    L10n.of(context).md5MissingFiles,
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  ...result.missingFiles.take(5).map((file) => Text('• $file')),
                  if (result.missingFiles.length > 5)
                    Text(L10n.of(context)
                        .md5AndMore(result.missingFiles.length - 5)),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(L10n.of(context).commonOk),
              ),
            ],
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isCalculating = false;
        _progress = 0.0;
        _currentFile = '';
      });

      if (context.mounted) {
        AnxToast.show(L10n.of(context).md5CalculationError(e.toString()));
      }
    }
  }

  Future<void> _showHttpProxyDialog(BuildContext context) async {
    final saved = await showDialog<bool>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (dialogContext) => const _HttpProxyDialog(),
    );
    if (saved == true && mounted) setState(() {});
  }
}

class _HttpProxyDialog extends StatefulWidget {
  const _HttpProxyDialog();

  @override
  State<_HttpProxyDialog> createState() => _HttpProxyDialogState();
}

class _HttpProxyDialogState extends State<_HttpProxyDialog> {
  late final TextEditingController hostController;
  late final TextEditingController portController;
  late final TextEditingController testUrlController;
  String? _result;
  bool _testing = false;

  final _resultKey = GlobalKey();

  void _report(String message) {
    setState(() => _result = message);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final result = _resultKey.currentContext;
      if (result != null && ModalRoute.of(result)?.isCurrent == true) {
        Scrollable.ensureVisible(result,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
      }
    });
  }

  @override
  void initState() {
    super.initState();
    hostController = TextEditingController(
        text:
            AnxHttpProxyOverrides.normalizedHost(Prefs().httpProxyHost) ?? '');
    portController =
        TextEditingController(text: Prefs().httpProxyPort.toString());
    testUrlController = TextEditingController(text: Prefs().httpProxyTestUrl);
  }

  @override
  void dispose() {
    hostController.dispose();
    portController.dispose();
    testUrlController.dispose();
    super.dispose();
  }

  Future<void> _testConnection() async {
    final host = AnxHttpProxyOverrides.normalizedHost(hostController.text);
    final port = int.tryParse(portController.text.trim());
    final testUrl = testUrlController.text.trim();

    if (host == null || port == null || port <= 0 || port > 65535) {
      _report(L10n.of(context).settingsAdvancedHttpProxyInvalidInput);
      return;
    }

    if (testUrl.isEmpty) {
      _report(L10n.of(context).commonInputCannotBeEmpty);
      return;
    }

    _testing = true;
    _report(L10n.of(context).settingsAdvancedHttpProxyTesting);

    final success = await AnxHttpProxyOverrides.testProxy(host, port, testUrl);

    if (!mounted) return;

    _testing = false;
    _report(success
        ? L10n.of(context).settingsAdvancedHttpProxyTestSuccess
        : L10n.of(context).settingsAdvancedHttpProxyTestFailed);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: Text(L10n.of(context).settingsAdvancedHttpProxyConfig),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: hostController,
            enabled: !_testing,
            onChanged: (_) => setState(() => _result = null),
            obscureText: hostController.text.contains('@'),
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              labelText: L10n.of(context).settingsAdvancedHttpProxyHost,
              hintText: L10n.of(context).settingsAdvancedHttpProxyHostHint,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: portController,
            enabled: !_testing,
            onChanged: (_) => setState(() => _result = null),
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              labelText: L10n.of(context).settingsAdvancedHttpProxyPort,
              hintText: L10n.of(context).settingsAdvancedHttpProxyPortHint,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: testUrlController,
            enabled: !_testing,
            onChanged: (_) => setState(() => _result = null),
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              labelText: L10n.of(context).settingsAdvancedHttpProxyTestUrl,
            ),
          ),
          if (_result != null)
            Semantics(key: _resultKey, liveRegion: true, child: Text(_result!)),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _testing ? null : _testConnection,
          child: Text(L10n.of(context).settingsAdvancedHttpProxyTest),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(L10n.of(context).commonCancel),
        ),
        TextButton(
          onPressed: _testing
              ? null
              : () {
                  final host =
                      AnxHttpProxyOverrides.normalizedHost(hostController.text);
                  final port = int.tryParse(portController.text.trim());
                  final testUrl = testUrlController.text.trim();
                  if (host == null ||
                      port == null ||
                      port <= 0 ||
                      port > 65535) {
                    _report(
                        L10n.of(context).settingsAdvancedHttpProxyInvalidInput);
                    return;
                  }

                  Prefs().httpProxyHost = host;
                  Prefs().httpProxyPort = port;
                  Prefs().httpProxyTestUrl =
                      testUrl.isEmpty ? 'https://google.com' : testUrl;
                  Navigator.of(context).pop(true);
                },
          child: Text(L10n.of(context).commonSave),
        ),
      ],
    );
  }
}

Future<void> showChangelog(BuildContext context) async {
  final currentVersion =
      InitializationCheck.currentVersion ?? await getAppVersion();
  if (!context.mounted || ModalRoute.isCurrentOf(context) == false) return;
  final lastVersion = Prefs().lastAppVersion ?? currentVersion;
  await showSettingsSheet(
    context,
    (sheetContext) => ChangelogScreen(
      lastVersion: lastVersion,
      currentVersion: currentVersion,
      onComplete: () => Navigator.pop(sheetContext),
    ),
  );
  if (lastVersion != currentVersion) Prefs().lastAppVersion = currentVersion;
}

Future<void> _showOnboarding(BuildContext context) => showSettingsSheet(
      context,
      (sheetContext) => Scaffold(
        body: OnboardingScreen(onComplete: () => Navigator.pop(sheetContext)),
      ),
    );

void onLogPressed(BuildContext context) {
  Navigator.push(
    context,
    settingsRoute(const LogPage(), context: context),
  );
}
