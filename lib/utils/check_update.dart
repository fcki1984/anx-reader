import 'dart:ffi';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/utils/app_version.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

Future<void> checkUpdate(bool manualCheck, {BuildContext? from}) async {
  if (!EnvVar.enableCheckUpdate) return;
  if (!manualCheck &&
      DateTime.now().difference(Prefs().lastShowUpdate) <
          const Duration(days: 1)) {
    return;
  }
  final context = from ?? navigatorKey.currentContext;
  if (context == null) return;
  Prefs().lastShowUpdate = DateTime.now();
  final currentVersion = await getAppVersion();
  if (!context.mounted) return;
  await showUpdateResult(
    context,
    manual: manualCheck,
    abi: Abi.current(),
    currentVersion: currentVersion,
    fetch: () async {
      final client = Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 15),
        headers: {
          'User-Agent': 'Anx-Reader',
          'Accept': 'application/vnd.github+json'
        },
      ));
      try {
        return (await client.get<Object>(latestReleaseApi)).data;
      } finally {
        client.close();
      }
    },
  );
}

Future<void> showUpdateResult(
  BuildContext context, {
  required bool manual,
  required Abi abi,
  required String currentVersion,
  required Future<Object?> Function() fetch,
}) async {
  if (!context.mounted) return;
  final l = L10n.of(context);
  ForkRelease? release;
  String? failure;
  try {
    release = forkReleaseFor(await fetch(), abi);
  } on DioException catch (error) {
    final status = error.response?.statusCode;
    failure = status != null
        ? '${l.forkUpdateServer} (HTTP $status)'
        : l.forkUpdateNetwork;
    AnxLog.warning('Update: ${error.type.name} $status');
  } catch (error) {
    failure = l.forkUpdateServer;
    AnxLog.warning('Update: ${error.runtimeType}');
  }
  if (!context.mounted || ModalRoute.of(context)?.isCurrent == false) return;
  final found = release;
  final newer =
      found == null ? null : hasNewerRelease(currentVersion, found.version);
  if (!manual && newer != true) return;
  await showDialog<void>(
    context: context,
    animationStyle: Prefs().eInkMode ? AnimationStyle.noAnimation : null,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: Text(newer == true
          ? l.commonNewVersion
          : newer == false
              ? l.commonNoNewVersion
              : l.aboutCheckForUpdates),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('GitHub · $forkRepository'),
          Text('${l.updateCurrentVersion} $currentVersion'),
          const SizedBox(height: 12),
          if (found == null || newer == null)
            Text(failure ?? l.forkUpdateUnavailable)
          else ...[
            if (newer) Text('${l.updateNewVersion} ${found.version}'),
            Text(l.forkUpdateAssets),
            for (final name in found.assets) SelectableText(name),
            const SizedBox(height: 12),
            Text(l.forkUpdateHint),
            if (newer && found.notes.isNotEmpty)
              StyledMarkdown(allowRemoteImages: false, data: found.notes),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(newer == true ? l.commonCancel : l.commonOk),
        ),
        if (newer == true && found != null)
          TextButton(
            onPressed: () =>
                launchUrl(found.page, mode: LaunchMode.externalApplication),
            child: Text(l.forkOpenRelease),
          ),
      ],
    ),
  );
}
