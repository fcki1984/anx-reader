import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/page/settings_page/developer/developer_options_page.dart';
import 'package:anx_reader/utils/app_version.dart';
import 'package:anx_reader/utils/check_update.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/widgets/settings/link_icon.dart';
import 'package:anx_reader/widgets/settings/settings_route.dart';
import 'package:anx_reader/widgets/settings/show_donate_dialog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:url_launcher/url_launcher.dart';

class About extends StatelessWidget {
  const About({super.key, this.leadingColor = false});
  final bool leadingColor;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      title: Text(L10n.of(context).appAbout),
      leading: Icon(Icons.info_outline,
          color: leadingColor ? Theme.of(context).colorScheme.primary : null),
      onTap: openAboutDialog,
    );
  }
}

Future<void> openAboutDialog() async {
  final version = await getAppVersion();
  final context = navigatorKey.currentContext;
  if (context == null) return;
  await showDialog<void>(
    context: context,
    animationStyle: Prefs().eInkMode ? AnimationStyle.noAnimation : null,
    builder: (_) => _AboutDialog(version),
  );
}

class _AboutDialog extends StatefulWidget {
  const _AboutDialog(this.version);
  final String version;

  @override
  State<_AboutDialog> createState() => _AboutDialogState();
}

class _AboutDialogState extends State<_AboutDialog> {
  int _taps = 0;
  DateTime? _lastTap;
  bool _checking = false;
  String? _versionFeedback;

  String get _version => '${widget.version}${kDebugMode ? ' (debug)' : ''}';

  Future<void> _copyVersion() async {
    final feedback = await _copy(context, _version);
    if (mounted) setState(() => _versionFeedback = feedback);
  }

  void _tapVersion() {
    final now = DateTime.now();
    if (_lastTap == null ||
        now.difference(_lastTap!) > const Duration(seconds: 2)) {
      _taps = 0;
    }
    _lastTap = now;
    if (++_taps < 7) {
      _copyVersion();
      return;
    }
    Prefs().developerOptionsEnabled = true;
    final navigator = Navigator.of(context);
    navigator.pop();
    navigator.push(settingsRoute(const DeveloperOptionsPage()));
  }

  Future<void> _check() async {
    setState(() => _checking = true);
    try {
      await checkUpdate(true, from: context);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<String> _copy(BuildContext context, String data) async {
    final l = L10n.of(context);
    try {
      await Clipboard.setData(ClipboardData(text: data));
      return l.notesPageCopied;
    } on PlatformException {
      return l.commonFailed;
    }
  }

  Future<void> _details(String title, List<String> paragraphs,
      {bool feedback = false}) {
    final l = L10n.of(context);
    String? copied;
    return showDialog<void>(
      context: context,
      animationStyle: Prefs().eInkMode ? AnimationStyle.noAnimation : null,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          scrollable: true,
          title: Text(title),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Anx Reader $_version\n$forkRepository'),
              for (final paragraph in paragraphs) ...[
                const SizedBox(height: 12),
                Text(paragraph),
              ],
              if (feedback) ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: () async {
                    final result = await _copy(context,
                        'Anx Reader $_version · $forkRepository\n\n${l.forkReportTemplate}');
                    if (context.mounted) update(() => copied = result);
                  },
                  icon: const Icon(Icons.copy),
                  label: Text(l.forkCopyReport),
                ),
                if (copied != null) Text(copied!),
                _link('GitHub · $forkRepository',
                    'https://github.com/$forkRepository'),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l.commonOk),
            ),
          ],
        ),
      ),
    );
  }

  Widget _link(String title, String url) => ListTile(
        title: Text(title),
        trailing: const Icon(Icons.open_in_new),
        onTap: () =>
            launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
      );

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
      content: SizedBox(
        width: 500,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Anx Reader',
                  style: Theme.of(context).textTheme.headlineSmall),
              const Text(forkRepository),
              const Divider(),
              ListTile(
                title: Text(l.appVersion),
                subtitle: Text([
                  _version,
                  if (_versionFeedback != null) _versionFeedback
                ].join('\n')),
                onTap: _tapVersion,
                trailing: IconButton(
                  tooltip: l.commonCopy,
                  onPressed: _copyVersion,
                  icon: const Icon(Icons.copy),
                ),
              ),
              if (EnvVar.enableCheckUpdate)
                ListTile(
                  title: Text(l.aboutCheckForUpdates),
                  subtitle: Text(l.forkUpdateHint),
                  trailing:
                      _checking ? const CircularProgressIndicator() : null,
                  onTap: _checking ? null : _check,
                ),
              ListTile(
                  title: Text(l.forkHelp),
                  onTap: () => _details(l.forkHelp, [l.forkHelpGuide])),
              ListTile(
                  title: Text(l.forkFeedback),
                  onTap: () => _details(l.forkFeedback, [l.forkFeedbackHint],
                      feedback: true)),
              ListTile(
                title: Text(l.serviceDataTitle),
                onTap: () => _details(l.serviceDataTitle, [
                  l.serviceDataRequests,
                  l.forkServiceAi,
                  l.serviceDataSync,
                  l.forkServiceLibrary,
                  l.forkServiceLocal,
                  l.forkServiceNetwork,
                ]),
              ),
              ListTile(
                title: Text(l.appLicense),
                onTap: () => showLicensePage(
                  context: context,
                  applicationName: 'Anx Reader',
                  applicationVersion: widget.version,
                ),
              ),
              const Divider(),
              Text(l.forkUpstream,
                  style: Theme.of(context).textTheme.titleMedium),
              _link(l.aboutPrivacyPolicy, 'https://anx.anxcye.com/privacy'),
              _link(l.aboutTermsOfUse, 'https://anx.anxcye.com/terms'),
              _link(l.aboutHelp, 'https://anx.anxcye.com/docs'),
              _link(l.appAuthor,
                  'https://github.com/Anxcye/anx-reader/graphs/contributors'),
              if (EnvVar.enableDonation)
                ListTile(
                  title: Text(l.appDonate),
                  subtitle: Text(l.forkDonation),
                  onTap: () => showDonateDialog(context),
                ),
              if (EnvVar.showBeian) ...[
                GestureDetector(
                  onTap: () {
                    launchUrl(Uri.parse('https://beian.miit.gov.cn/'),
                        mode: LaunchMode.externalApplication);
                  },
                  child: const Text('闽ICP备2025091402号-1A'),
                ),
                const Divider(),
              ],
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    linkIcon(
                        icon: Icon(
                          IonIcons.earth,
                          color: Theme.of(context).colorScheme.secondary,
                        ),
                        url: 'https://anx.anxcye.com',
                        mode: LaunchMode.externalApplication),
                    linkIcon(
                        icon: Icon(
                          IonIcons.logo_github,
                          color: Theme.of(context).colorScheme.secondary,
                        ),
                        url: 'https://github.com/Anxcye/anx-reader',
                        mode: LaunchMode.externalApplication),
                    if (EnvVar.showTelegramLink)
                      linkIcon(
                          icon: Icon(
                            Icons.telegram,
                            color: Theme.of(context).colorScheme.secondary,
                          ),
                          url: 'https://t.me/AnxReader',
                          mode: LaunchMode.externalApplication),
                    linkIcon(
                        icon: Image.asset(
                          'assets/images/xiaohongshu.png',
                          color: Theme.of(context).colorScheme.secondary,
                        ),
                        url:
                            'https://www.xiaohongshu.com/user/profile/5d403f3e00000000100151ff',
                        mode: LaunchMode.externalApplication),
                    linkIcon(
                        icon: Padding(
                          padding: const EdgeInsets.all(4.0),
                          child: Image.asset(
                            'assets/images/qq.png',
                            color: Theme.of(context).colorScheme.secondary,
                          ),
                        ),
                        // qq group url is so crazy
                        url:
                            'http://qm.qq.com/cgi-bin/qm/qr?_wv=1027&k=8BYItJOMz4RCQJoHAAei7FV-nGB0iT8O&authKey=MD6a7gI%2FENiMr32rQRTLx2BpzTaa1wO9Qfmhx9ETcaLS%2FdcOFeptvVH9FWfvUpL2&noverify=0&group_code=1042905699',
                        mode: LaunchMode.externalApplication),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
