import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/webdav/test_webdav.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

AbstractSettingsTile webdavSwitch(
    BuildContext context, Function setState, WidgetRef ref) {
  return SettingsTile.switchTile(
    leading: const Icon(Icons.cached),
    initialValue: Prefs().webdavStatus,
    onToggle: (bool value) async {
      setState(() => Prefs().saveWebdavStatus(value));
      if (!value) return;
      if (SyncClientFactory.currentClient == null) {
        SyncClientFactory.initializeCurrentClient();
      }
      final client = SyncClientFactory.currentClient;
      final t = L10n.of(context);
      // The session changes on every login and off/on transition, even A → B → A.
      bool current() =>
          Prefs().webdavStatus &&
          identical(client, SyncClientFactory.currentClient);
      void failed(String reason) {
        if (!current()) return;
        Prefs().saveWebdavStatus(false);
        if (!context.mounted) return;
        setState(() {});
        AnxToast.show(reason);
      }

      if (client == null || !client.isConfigured) {
        failed(t.webdavSetInfoFirst);
        return;
      }
      try {
        await client.ping();
      } catch (_) {
        failed(t.webdavConnectionFailed);
        return;
      }
      if (!context.mounted || !current()) return;
      if (Prefs().syncV2Enabled) {
        await ref.read(syncProvider.notifier).syncData(
              SyncDirection.both,
              ref,
              trigger: SyncTrigger.manual,
            );
      } else {
        await chooseDirection(ref);
      }
    },
    title: Text(L10n.of(context).settingsSyncEnableWebdav),
  );
}
