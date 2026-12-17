import 'dart:ffi';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/utils/app_version.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:url_launcher/url_launcher.dart';

Future<void> checkUpdate(bool manualCheck) async {
  if (!EnvVar.enableCheckUpdate) {
    return;
  }
  if (!manualCheck &&
      DateTime.now().difference(Prefs().lastShowUpdate) <
          const Duration(days: 1)) {
    return;
  }
  Prefs().lastShowUpdate = DateTime.now();

  final context = navigatorKey.currentContext;
  if (context == null) return;
  final client = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 10),
    receiveTimeout: const Duration(seconds: 15),
    headers: {
      'User-Agent': 'Anx-Reader',
      'Accept': 'application/vnd.github+json'
    },
  ));
  try {
    final response = await client.get<Map<String, dynamic>>(latestReleaseApi);
    final release = forkReleaseFor(response.data, Abi.current());
    final currentVersion = (await getAppVersion()).split('+').first;
    if (!context.mounted) return;
    if (release == null ||
        hasNewerRelease(currentVersion, release.version) != true) {
      if (manualCheck) AnxToast.show(L10n.of(context).commonNoNewVersion);
      return;
    }
    SmartDialog.show(
      builder: (context) {
        final l = L10n.of(context);
        return AlertDialog(
          title: Text(l.commonNewVersion,
              style: const TextStyle(fontWeight: FontWeight.bold)),
          content: SingleChildScrollView(
            child: StyledMarkdown(
              allowRemoteImages: false,
              data: '### ${l.updateNewVersion} ${release.version}\n\n'
                  '${l.updateCurrentVersion} $currentVersion\n\n'
                  '${release.notes}',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => SmartDialog.dismiss(),
              child: Text(l.commonCancel),
            ),
            TextButton(
              onPressed: () =>
                  launchUrl(release.page, mode: LaunchMode.externalApplication),
              child: Text(l.updateViaGithub),
            ),
          ],
        );
      },
    );
  } catch (e) {
    if (manualCheck && context.mounted) {
      AnxToast.show(L10n.of(context).commonFailed);
    }
    AnxLog.warning('Update: Failed to check for updates $e');
  } finally {
    client.close();
  }
}
