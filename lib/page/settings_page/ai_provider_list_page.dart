import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai_provider_detail_page.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/ai_services.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum _ProviderAction { makeDefault, delete }

class AiProviderListPage extends ConsumerWidget {
  const AiProviderListPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = L10n.of(context);
    final providers = ref.watch(aiProvidersProvider);
    final selectedId =
        ref.watch(aiProvidersProvider.notifier).getSelectedProvider()?.id;

    if (CloudAi.active) {
      return Scaffold(
        appBar: AppBar(title: Text(l10n.settingsAiProviders)),
        body: ListView(children: [
          ListTile(
            leading: const Icon(Icons.cloud_outlined),
            title: Text(l10n.cloudServicesTitle),
            subtitle: Text(CloudAi.changed
                ? l10n.cloudServicesChanged
                : !CloudAi.connected
                    ? l10n.cloudServicesFailed
                    : l10n.cloudServicesManaged),
          ),
          if (providers.isEmpty) ListTile(title: Text(l10n.aiSceneUnavailable)),
          for (final p in providers)
            ExpansionTile(
              leading: p.id == selectedId
                  ? Tooltip(
                      message: l10n.settingsAiProviderDefault,
                      child: const Icon(Icons.star_rounded))
                  : null,
              title: Text(p.title),
              subtitle: Text([
                Uri.parse(p.url).host,
                p.model,
                if (!p.enabled)
                  l10n.aiSceneDisabled
                else if (!CloudAi.connected)
                  l10n.aiSceneUnavailable,
              ].join(' · ')),
              children: [
                for (final model in p.availableModels)
                  ListTile(
                    title: Text(model),
                    subtitle: Text([
                      CloudAi.wireProtocol(p.protocolFor(model)),
                      if (p.modelContextLimits[model] case final limit?)
                        '$limit tokens',
                    ].join(' · ')),
                  ),
              ],
            ),
        ]),
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.settingsAiProviders),
        actions: [
          IconButton(
            icon: const Icon(Icons.add),
            onPressed: () => _addProvider(context),
            tooltip: l10n.settingsAiProvidersAdd,
          ),
        ],
      ),
      body: providers.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(l10n.aiProviderEmpty, textAlign: TextAlign.center),
              ),
            )
          : ListView.builder(
              itemCount: providers.length,
              itemBuilder: (context, index) {
                final provider = providers[index];
                final isSelected = provider.id == selectedId;
                final hasValidKey = provider.hasValidKey;
                final model = defaultAiModel(provider);

                return ListTile(
                  leading: _buildProviderLogo(provider),
                  title: Row(
                    children: [
                      if (isSelected) ...[
                        Tooltip(
                          message: l10n.settingsAiProviderDefault,
                          child: Icon(Icons.star_rounded,
                              size: 18,
                              color: Theme.of(context).colorScheme.primary),
                        ),
                        const SizedBox(width: 4),
                      ],
                      Expanded(
                          child: Text(provider.title,
                              maxLines: 2, overflow: TextOverflow.ellipsis)),
                    ],
                  ),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        provider.url,
                        style: Theme.of(context).textTheme.bodySmall,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (!hasValidKey)
                        Text(
                          l10n.settingsAiProviderNoValidKeys,
                          style: TextTheme.of(context).bodySmall?.copyWith(
                                color: Theme.of(context).colorScheme.error,
                              ),
                        ),
                      if (model.isNotEmpty &&
                          !provider.availableModels.contains(model))
                        Text('$model · ${l10n.aiSceneUnavailable}',
                            style: TextStyle(
                                color: Theme.of(context).colorScheme.error)),
                    ],
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Switch(
                        value: provider.enabled,
                        onChanged: (value) {
                          if (CloudAi.active) return;
                          if (!value) {
                            _confirmStop(context, ref, provider, delete: false);
                          } else {
                            ref
                                .read(aiProvidersProvider.notifier)
                                .toggleProvider(provider.id, true);
                          }
                        },
                      ),
                      PopupMenuButton<_ProviderAction>(
                        key: ValueKey('provider-actions:${provider.id}'),
                        onSelected: (action) {
                          if (CloudAi.active) return;
                          if (action == _ProviderAction.delete) {
                            _confirmStop(context, ref, provider);
                          } else {
                            ref
                                .read(aiProvidersProvider.notifier)
                                .setSelectedProvider(provider.id);
                          }
                        },
                        itemBuilder: (_) => [
                          if (!isSelected)
                            PopupMenuItem(
                              value: _ProviderAction.makeDefault,
                              child: Text(l10n.settingsAiProviderSetDefault),
                            ),
                          PopupMenuItem(
                            value: _ProviderAction.delete,
                            child: Text(l10n.commonDelete,
                                style: TextStyle(
                                    color:
                                        Theme.of(context).colorScheme.error)),
                          ),
                        ],
                      ),
                    ],
                  ),
                  onTap: () async {
                    if (CloudAi.active) return;
                    await Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (context) => AiProviderDetailPage(
                            providerId: provider.id, preset: provider),
                      ),
                    );
                  },
                  onLongPress: () => _confirmStop(context, ref, provider),
                );
              },
            ),
    );
  }

  Widget _buildProviderLogo(AiProvider provider) {
    if (provider.logoAsset != null) {
      return Image.asset(
        provider.logoAsset!,
        width: 32,
        height: 32,
        errorBuilder: (context, error, stackTrace) =>
            _buildFallbackAvatar(provider),
      );
    }
    return _buildFallbackAvatar(provider);
  }

  Widget _buildFallbackAvatar(AiProvider provider) {
    return CircleAvatar(
      child: Text(
        provider.title.isNotEmpty ? provider.title[0].toUpperCase() : '?',
      ),
    );
  }

  Future<void> _addProvider(BuildContext context) async {
    final l10n = L10n.of(context);
    final choice = await showDialog<AiProvider>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(l10n.settingsAiProvidersAdd),
        children: [
          for (final preset in aiProviderPresets())
            ListTile(
              leading: _buildProviderLogo(preset),
              title: Text(preset.title),
              onTap: () => Navigator.pop(context, preset),
            ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.tune),
            title: Text(l10n.aiProviderCustom),
            subtitle:
                const Text('Chat Completions · Responses · Claude · Gemini'),
            onTap: () => Navigator.pop(
                context,
                const AiProvider(
                  id: '',
                  title: '',
                  url: '',
                  protocol: AiProtocol.openai,
                )),
          ),
        ],
      ),
    );
    if (choice == null || !context.mounted || CloudAi.active) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) =>
            AiProviderDetailPage(providerId: null, preset: choice),
      ),
    );
  }

  Future<void> _confirmStop(
    BuildContext context,
    WidgetRef ref,
    AiProvider provider, {
    bool delete = true,
  }) async {
    if (CloudAi.active) return;
    final l10n = L10n.of(context);
    final providers = ref.read(aiProvidersProvider);
    final chat = aiDestination(providers, AiScenario.chat);
    final compact = CompactionOptions.read();
    final dependencies = <String>[
      if (ref.read(aiProvidersProvider.notifier).getSelectedProvider()?.id ==
          provider.id)
        l10n.settingsAiProviderDefault,
      for (final scenario in AiScenario.values)
        if ((getAiRoute(scenario) ??
                    switch (scenario) {
                      AiScenario.title || AiScenario.followUp => chat,
                      _ => aiDestination(providers, scenario),
                    })
                .providerId ==
            provider.id)
          [
            aiScenarioLabel(l10n, scenario),
            if (!isAiScenarioEnabled(scenario)) l10n.settingsAiProviderDisabled,
          ].join(' · '),
      if ((compact.route ?? chat).providerId == provider.id)
        l10n.compactSettings,
      if (MemoryBackground.route?.providerId == provider.id)
        l10n.aiMemoryAutomatic,
      if (SearchAgent.book.route?.providerId == provider.id)
        l10n.bookAgentTitle,
      if (SearchAgent.web.route?.providerId == provider.id) l10n.webAgentTitle,
    ];
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(delete
            ? l10n.settingsAiProviderDeleteConfirm
            : l10n.aiProviderStop),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(provider.title,
                style: Theme.of(context).textTheme.titleMedium),
            Text(provider.url),
            if (dependencies.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(l10n.aiProviderAffected),
              for (final name in dependencies) Text('• $name'),
            ],
            const SizedBox(height: 12),
            Text(l10n.aiProviderKeepRoutes),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(delete ? l10n.commonDelete : l10n.aiProviderStop),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted && !CloudAi.active) {
      final editor = ref.read(aiProvidersProvider.notifier);
      if (delete) {
        editor.deleteProvider(provider.id);
      } else {
        editor.toggleProvider(provider.id, false);
      }
    }
  }
}
