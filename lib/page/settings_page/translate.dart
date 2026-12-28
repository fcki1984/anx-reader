import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/page/settings_page/translation_template.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/reading_cache.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/service/translate/cloud_translate.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/widgets/settings/service_config_form.dart';
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/widgets/settings/settings_title.dart';
import 'package:flutter/material.dart';

String _translationModel(L10n l) {
  if (!isAiScenarioEnabled(AiScenario.translate)) return l.aiSceneOff;
  final providers = loadAiProviders();
  final provider = resolveAiProvider(providers, AiScenario.translate);
  final issue = aiScenarioIssue(l, providers, AiScenario.translate);
  if (provider == null || issue != null) {
    if (getAiRoute(AiScenario.translate) == null &&
        providers.isEmpty &&
        !Prefs().prefs.containsKey('selectedAiService')) {
      return l.aiSceneConfigureModel;
    }
    return issue ?? l.aiSceneConfigureModel;
  }
  return '${provider.title} · ${provider.model}';
}

Widget _translationModelTile() => StatefulBuilder(builder: (context, update) {
      final l = L10n.of(context);
      return ListTile(
        title: Text(l.aiSceneTranslateProvider),
        subtitle: Text(_translationModel(l)),
        trailing: const Icon(Icons.chevron_right),
        onTap: () async {
          await showAiScenarioSettings(context, AiScenario.translate);
          if (context.mounted) update(() {});
        },
      );
    });

class TranslateSetting extends StatelessWidget {
  const TranslateSetting({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: Listenable.merge([Prefs(), CloudServiceProfile.changes]),
      builder: (context, _) {
        final l = L10n.of(context);
        final prefs = Prefs();
        final services = prefs.translationServices;
        return settingsSections(sections: [
          if (CloudTranslateProvider.scope != null)
            SettingsSection(tiles: [
              CustomSettingsTile(
                  child: ListTile(
                title: Text(l.cloudServicesTitle),
                subtitle: Text(l.cloudServicesManaged),
              ))
            ])
          else
            SettingsSection(
                title: Text(l.translationServiceConfiguration),
                tiles: [
                  for (final service in services)
                    CustomSettingsTile(
                        child: ListTile(
                      key: ValueKey(service),
                      leading: Icon(
                          service.isWebView ? Icons.language : Icons.translate),
                      title: Text(service.getLabel(context)),
                      subtitle: service == prefs.translateService ||
                              service == prefs.fullTextTranslateService
                          ? Text([
                              if (service == prefs.translateService)
                                l.underlineTranslation,
                              if (service == prefs.fullTextTranslateService)
                                l.fullTextTranslation
                            ].join(' · '))
                          : null,
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => _editService(context, service),
                    )),
                  if (services.length < TranslateService.activeValues.length)
                    CustomSettingsTile(
                        child: ListTile(
                      textColor: Theme.of(context).colorScheme.primary,
                      iconColor: Theme.of(context).colorScheme.primary,
                      leading: const Icon(Icons.add),
                      title: Text(l.translationAddService),
                      subtitle: services.isEmpty
                          ? Text(l.translationAddHint,
                              style: Theme.of(context).textTheme.bodySmall)
                          : null,
                      onTap: () => _addService(context),
                    )),
                ]),
          SettingsSection(title: Text(l.underlineTranslation), tiles: [
            CustomSettingsTile(
                child: _TranslationPreferences(
                    full: false, current: prefs.translateService)),
            CustomSettingsTile(
                child: StatefulBuilder(
                    builder: (context, update) => SwitchListTile(
                          title: Text(l.readingPageAutoTranslateSelection),
                          subtitle:
                              Text(l.readingPageAutoTranslateSelectionTip),
                          value: CloudTranslateProvider.autoSelection,
                          onChanged: (v) async {
                            await CloudTranslateProvider.setAutoSelection(v);
                            if (context.mounted) update(() {});
                          },
                        ))),
          ]),
          SettingsSection(title: Text(l.fullTextTranslation), tiles: [
            CustomSettingsTile(
                child: _TranslationPreferences(
                    full: true, current: prefs.fullTextTranslateService)),
          ]),
          SettingsSection(tiles: [
            const ReadingCacheTile(),
            if (EnvVar.enableAIFeature && CloudTranslateProvider.scope == null)
              SettingsTile.navigation(
                leading: const Icon(Icons.translate),
                title: Text(l.translationTemplate),
                description: Text(l.translationTemplateScope),
                onPressed: showTranslationTemplate,
              ),
          ]),
          const SettingsSection(
              tiles: [CustomSettingsTile(child: SizedBox(height: 84))]),
        ]);
      });
}

class FullTextTranslationConfig extends StatelessWidget {
  const FullTextTranslationConfig({super.key, required this.setState});
  final VoidCallback setState;

  @override
  Widget build(BuildContext context) => _TranslationPreferences(
      full: true,
      current: Prefs().fullTextTranslateService,
      onChange: setState);
}

class _TranslationPreferences extends StatelessWidget {
  const _TranslationPreferences(
      {required this.full, required this.current, this.onChange});
  final TranslateService current;
  final bool full;
  final VoidCallback? onChange;

  @override
  Widget build(BuildContext context) {
    final prefs = Prefs();
    final l = L10n.of(context);

    Future<void> pickService() async {
      final services = {
        current,
        ...prefs.translationServices.where((s) => !full || !s.isWebView)
      };
      final options = _available(full).where((s) => !services.contains(s));
      final selected = await showModalBottomSheet<TranslateService>(
          context: context,
          showDragHandle: true,
          builder: (ctx) => SafeArea(
                  child: SingleChildScrollView(
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                for (final s in services)
                  ListTile(
                      title: Text(s.getLabel(ctx)),
                      subtitle: s == TranslateService.ai
                          ? Text(_translationModel(l))
                          : null,
                      trailing: s == current ? const Icon(Icons.check) : null,
                      onTap: () => Navigator.pop(ctx, s)),
                if (options.isNotEmpty)
                  ListTile(
                      leading: const Icon(Icons.add),
                      title: Text(l.translationAddService),
                      onTap: () async {
                        final added =
                            await _addService(ctx, full: full, except: current);
                        if (ctx.mounted && added != null)
                          Navigator.pop(ctx, added);
                      }),
              ]))));
      if (selected == null || !context.mounted) return;
      if (full) {
        prefs.fullTextTranslateService = selected;
      } else {
        prefs.translateService = selected;
      }
      onChange?.call();
    }

    Widget lang(bool from) {
      final choice = prefs.translationLanguage(source: from, fullText: full);
      return Expanded(
          child: TextButton(
              key: ValueKey((full ? 'full' : 'selection') +
                  (from ? '-language-from' : '-language-to')),
              onPressed: () async {
                await showModalBottomSheet<void>(
                    context: context,
                    builder: (_) =>
                        TranslateLangPicker(isFrom: from, isWebView: full));
                if (context.mounted) onChange?.call();
              },
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Text(choice.value.getNative(context), textAlign: TextAlign.center),
                if (choice.selected == null)
                  Text(l.settingsTranslateFollowDefault,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall),
              ])));
    }

    return Column(children: [
      if (CloudTranslateProvider.scope != null)
        ListTile(title: Text(CloudTranslateProvider(current, fullText: full).getLabel(context)))
      else
        ListTile(
            title: Text(current.getLabel(context)),
            trailing: const Icon(Icons.expand_more),
            onTap: pickService),
      if (CloudTranslateProvider.scope == null &&
          current == TranslateService.ai)
        _translationModelTile(),
      Row(children: [
        lang(true),
        const Icon(Icons.arrow_forward, size: 18),
        lang(false)
      ]),
    ]);
  }
}

Iterable<TranslateService> _available(bool full) =>
    TranslateService.activeValues.where((s) => !full || !s.isWebView);

Future<TranslateService?> _addService(BuildContext context,
    {bool full = false, TranslateService? except}) async {
  final saved = Prefs().translationServices;
  final items =
      _available(full).where((s) => s != except && !saved.contains(s));
  final selected = await showModalBottomSheet<TranslateService>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
              child: SingleChildScrollView(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final service in items)
              ListTile(
                  leading: Icon(
                      service.isWebView ? Icons.language : Icons.translate),
                  title: Text(service.getLabel(ctx)),
                  onTap: () => Navigator.pop(ctx, service)),
          ]))));
  if (selected == null || !context.mounted) return null;
  if (selected.isWebView) {
    Prefs().addTranslationService(selected);
    return selected;
  }
  return (await _editService(context, selected, adding: true)) == true
      ? selected
      : null;
}

Future<bool?> _editService(BuildContext context, TranslateService service,
    {bool adding = false}) {
  final prefs = Prefs();
  final l = L10n.of(context);
  final fields = getTranslateServiceConfigItems(context, service);
  final initial = getTranslateServiceConfig(service);
  final address = fields.where((field) => field.key == 'api_url').firstOrNull;
  var draft = Map<String, dynamic>.of(initial);
  final inUse = prefs.translateService == service ||
      prefs.fullTextTranslateService == service;
  return showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (ctx) {
        bool save() {
          if (address != null &&
              !ServiceConfigForm.validAddress(address, draft)) {
            return false;
          }
          saveTranslateServiceConfig(service, draft);
          prefs.addTranslationService(service);
          return true;
        }

        return SafeArea(
            child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(
                    20, 0, 20, 16 + MediaQuery.viewInsetsOf(ctx).bottom),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(service.getLabel(ctx),
                          style: Theme.of(ctx).textTheme.titleLarge),
                      const SizedBox(height: 12),
                      if (service == TranslateService.ai)
                        _translationModelTile()
                      else if (fields.isNotEmpty)
                        ServiceConfigForm(
                            key: ValueKey(service),
                            configItems: fields,
                            addressField: address?.key,
                            initialConfig: initial,
                            onConfigChanged: (v) => draft = v),
                      if (inUse && !adding)
                        Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Text(l.translationSwitchFirst,
                                style: Theme.of(ctx).textTheme.bodySmall)),
                      Wrap(alignment: WrapAlignment.end, spacing: 8, children: [
                        if (!adding && !inUse)
                          TextButton(
                              onPressed: () async {
                                final confirmed = await showDialog<bool>(
                                    context: ctx,
                                    builder: (c) => AlertDialog(
                                          title: Text(service.getLabel(c)),
                                          content:
                                              Text(l.translationRemoveConfirm),
                                          actions: [
                                            TextButton(
                                                onPressed: () =>
                                                    Navigator.pop(c),
                                                child: Text(l.commonCancel)),
                                            TextButton(
                                                onPressed: () =>
                                                    Navigator.pop(c, true),
                                                child: Text(l.commonRemove))
                                          ],
                                        ));
                                if (confirmed == true &&
                                    ctx.mounted &&
                                    prefs.removeTranslationService(service))
                                  Navigator.pop(ctx, false);
                              },
                              child: Text(l.commonRemove,
                                  style: TextStyle(
                                      color: Theme.of(ctx).colorScheme.error))),
                        if (!service.isWebView)
                          OutlinedButton(
                              onPressed: () async {
                                if (!save()) return;
                                try {
                                  final result = await translateTextOnly(
                                      'Hello, world!',
                                      service: service);
                                  if (!ctx.mounted) return;
                                  await showDialog<void>(
                                      context: ctx,
                                      builder: (c) => AlertDialog(
                                              title: Text(service.getLabel(c)),
                                              content:
                                                  Column(
                                                      mainAxisSize:
                                                          MainAxisSize.min,
                                                      children: [
                                                    Text(
                                                        '${prefs.translateFrom.getNative(c)} → ${prefs.translateTo.getNative(c)}'),
                                                    const Divider(),
                                                    Text(result),
                                                  ]),
                                              actions: [
                                                TextButton(
                                                    onPressed: () =>
                                                        Navigator.pop(c),
                                                    child: Text(
                                                        L10n.of(c).commonOk))
                                              ]));
                                  if (ctx.mounted) Navigator.pop(ctx, true);
                                } catch (_) {
                                  if (!ctx.mounted) return;
                                  await showDialog<void>(
                                      context: ctx,
                                      builder: (c) => AlertDialog(
                                              title: Text(service.getLabel(c)),
                                              content:
                                                  Text(l.translationTestFailed),
                                              actions: [
                                                TextButton(
                                                    onPressed: () =>
                                                        Navigator.pop(c),
                                                    child: Text(
                                                        L10n.of(c).commonOk))
                                              ]));
                                }
                              },
                              child: Text(l.translationSaveTest)),
                        FilledButton(
                            onPressed: () {
                              if (!save()) return;
                              Navigator.pop(ctx, true);
                            },
                            child: Text(adding
                                ? l.translationAddService
                                : l.commonSave))
                      ])
                    ])));
      });
}

class TranslateLangPicker extends StatelessWidget {
  const TranslateLangPicker(
      {super.key, required this.isFrom, this.isWebView = false});

  final bool isFrom;
  final bool isWebView;

  @override
  Widget build(BuildContext context) {
    final prefs = Prefs();
    final choice = prefs.translationLanguage(source: isFrom, fullText: isWebView);
    final languages = LangListEnum.values
        .where((language) => isFrom || language != LangListEnum.auto)
        .toList();
    void choose(LangListEnum? language) {
      prefs.setTranslationLanguage(language, source: isFrom, fullText: isWebView);
      Navigator.pop(context);
    }

    return ListView.builder(
      itemCount: languages.length + 1,
      itemBuilder: (context, index) {
        final language = index == 0 ? null : languages[index - 1];
        final selected = language == choice.selected;
        return ListTile(
          key: ValueKey('translation-language-${language?.code ?? 'default'}'),
          title: Text(language?.getNative(context) ??
              L10n.of(context).settingsTranslateFollowDefault),
          subtitle: Text(language == null
              ? choice.fallback.getNative(context)
              : language.code),
          selected: selected,
          trailing: selected ? const Icon(Icons.check) : null,
          onTap: () => choose(language),
        );
      },
    );
  }
}
