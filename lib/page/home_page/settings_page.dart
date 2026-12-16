import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/iap_page.dart';
import 'package:anx_reader/page/settings_page/more_settings_page.dart';
import 'package:anx_reader/providers/iap.dart';
import 'package:anx_reader/service/iap/iap_service.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/widgets/settings/about.dart';
import 'package:anx_reader/widgets/settings/theme_mode.dart';
import 'package:anx_reader/widgets/settings/webdav_switch.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key, this.controller});

  final ScrollController? controller;

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  late final ScrollController _scrollController =
      widget.controller ?? ScrollController();
  @override
  void dispose() {
    if (widget.controller == null) _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        centerTitle: false,
        title: Text(L10n.of(context).navBarSettings),
      ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            controller: _scrollController,
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 80),
            children: [
              const Padding(
                padding: EdgeInsets.only(bottom: 16),
                child: ChangeThemeMode(),
              ),
              FilledContainer(
                child: Material(
                  type: MaterialType.transparency,
                  child: ListTileTheme.merge(
                    iconColor: theme.colorScheme.primary,
                    child: Column(children: [
                      webdavSwitch(context, setState, ref),
                      const Divider(height: 1, indent: 50),
                      const MoreSettings(),
                      if (EnvVar.enableInAppPurchase)
                        ListTile(
                          title: Text(L10n.of(context).iapPageTitle),
                          leading: const Icon(Icons.star_outline),
                          subtitle: Text(ref.watch(iapProvider).maybeWhen(
                                data: (state) => state.status.title(context),
                                orElse: () => L10n.of(context).iapStatusUnknown,
                              )),
                          onTap: () {
                            Navigator.push(
                                context,
                                MaterialPageRoute(
                                    builder: (context) => const IAPPage()));
                          },
                        ),
                      const About(),
                    ]),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
