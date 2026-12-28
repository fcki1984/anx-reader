import 'dart:async';

import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/cloud_services.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/ai_failure.dart';
import 'package:anx_reader/service/config/service_endpoint.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/model_picker_dialog.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:uuid/uuid.dart';

enum _ModelAction { inherit, chat, responses, contextLimit, remove }

Stream<String> testAiProviderModel(
  AiProvider draft,
  String model,
  CancelableLangchainRunner runner,
) =>
    aiGenerateStream(
      [ChatMessage.humanText('Reply with OK.')],
      explicitProvider: draft.copyWith(
        model: model,
        protocol: draft.protocolFor(model),
        reasoningEffort: AiReasoningEffort.auto,
      ),
      runner: runner,
    );

class AiProviderDetailPage extends ConsumerStatefulWidget {
  final String? providerId; // null for new provider
  final AiProvider? preset;

  const AiProviderDetailPage({
    super.key,
    required this.providerId,
    this.preset,
  });

  @override
  ConsumerState<AiProviderDetailPage> createState() =>
      _AiProviderDetailPageState();
}

class _AiProviderDetailPageState extends ConsumerState<AiProviderDetailPage> {
  late TextEditingController _nameController;
  late TextEditingController _urlController;
  late final AiProvider _original;
  late final List<String> _models;
  late final Map<String, String> _modelProtocols;
  late final Map<String, int> _contextLimits;
  final _changedLimits = <String>{};
  late String _defaultModel;
  bool _defaultChanged = false;

  AiProtocol _selectedProtocol = AiProtocol.openai;
  List<AiApiKey> _apiKeys = [];
  final _visibleKeyIds = <String>{};
  bool _isModified = false;
  bool get _isOpenAi =>
      _selectedProtocol == AiProtocol.openai ||
      _selectedProtocol == AiProtocol.responses;

  @override
  void initState() {
    super.initState();

    // Keep the local item tapped in the list. A background sync can replace
    // the catalog between the tap and the first frame of the editor.
    _original = widget.preset ??
        (widget.providerId == null
            ? AiProvider(
                id: const Uuid().v4(),
                title: '',
                url: '',
                protocol: AiProtocol.openai)
            : ref
                .read(aiProvidersProvider)
                .firstWhere((p) => p.id == widget.providerId));
    _nameController = TextEditingController(text: _original.title);
    _urlController = TextEditingController(text: _original.url);
    _models = _original.availableModels.toList();
    _modelProtocols = Map.of(_original.modelProtocols);
    _contextLimits = Map.of(_original.modelContextLimits);
    _defaultModel = defaultAiModel(_original);
    _selectedProtocol = _original.protocol;
    _isModified = widget.providerId == null && widget.preset != null;
    _apiKeys = _original.apiKeys.toList();

    _nameController.addListener(() => setState(() => _isModified = true));
  }

  @override
  void dispose() {
    _nameController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    ref.watch(aiProvidersProvider);
    if (CloudAi.active) {
      return Scaffold(
        appBar: AppBar(title: Text(l10n.settingsAiProviders)),
        body: ListView(children: [
          ListTile(
            leading: const Icon(Icons.cloud_outlined),
            title: Text(l10n.cloudServicesTitle),
            subtitle: Text(l10n.cloudServicesManaged),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const CloudServicesPage()),
            ),
          ),
        ]),
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.providerId == null
            ? l10n.settingsAiProvidersAdd
            : l10n.settingsAiProviderName),
        actions: [
          if (_isModified)
            TextButton(
              onPressed: _saveProvider,
              child: Text(l10n.commonSave),
            ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Provider Name
            TextField(
              controller: _nameController,
              decoration: InputDecoration(
                labelText: l10n.settingsAiProviderName,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),

            DropdownButtonFormField<AiProtocol>(
              initialValue: _selectedProtocol,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: l10n.settingsAiProviderProtocol,
                border: const OutlineInputBorder(),
              ),
              items: [
                for (final protocol in AiProtocol.values)
                  DropdownMenuItem(
                    value: protocol,
                    child: Text(_protocolLabel(protocol),
                        overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (protocol) {
                if (protocol == null) return;
                setState(() {
                  _selectedProtocol = protocol;
                  _isModified = true;
                });
              },
            ),
            const SizedBox(height: 16),

            // API URL
            TextField(
              controller: _urlController,
              keyboardType: TextInputType.url,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => setState(() {
                _isModified = true;
                _apiKeys.clear();
                _visibleKeyIds.clear();
              }),
              decoration: InputDecoration(
                errorMaxLines: 4,
                errorText: _urlController.text.isEmpty ||
                        validServiceAddress(_urlController.text)
                    ? null
                    : l10n.serviceEndpointInvalid,
                labelText: l10n.settingsAiProviderUrl,
                border: const OutlineInputBorder(),
                helperText: _isOpenAi ? l10n.settingsAiProviderUrlHint : null,
              ),
            ),
            const SizedBox(height: 16),

            Text(l10n.serviceAddressKeyWarning,
                style: Theme.of(context).textTheme.bodySmall),
            // API Keys Section
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(l10n.settingsAiProviderApiKeys,
                    style: Theme.of(context).textTheme.titleMedium),
                IconButton(
                  icon: const Icon(Icons.add),
                  onPressed: _addApiKey,
                  tooltip: l10n.settingsAiProviderAddKey,
                ),
              ],
            ),
            const SizedBox(height: 8),

            if (_apiKeys.isEmpty)
              Text(l10n.settingsAiProviderNoValidKeys,
                  style: Theme.of(context).textTheme.bodySmall)
            else
              ..._apiKeys.asMap().entries.map((entry) {
                final index = entry.key;
                final apiKey = entry.value;
                return _buildApiKeyTile(apiKey, index);
              }),

            const SizedBox(height: 24),

            Row(
              children: [
                Expanded(
                    child: Text(l10n.aiCatalogModels,
                        style: Theme.of(context).textTheme.titleMedium)),
                TextButton.icon(
                  onPressed: _addModels,
                  icon: const Icon(Icons.add),
                  label: Text(l10n.aiCatalogAdd),
                ),
              ],
            ),
            if (_defaultModel.isNotEmpty && !_models.contains(_defaultModel))
              Text('$_defaultModel · ${l10n.aiSceneUnavailable}',
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
            for (final model in _models) _buildModelTile(model),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }

  String _protocolLabel(AiProtocol protocol) {
    final l10n = L10n.of(context);
    return switch (protocol) {
      AiProtocol.openai => l10n.aiCatalogChat,
      AiProtocol.responses => l10n.aiCatalogResponses,
      AiProtocol.claude => l10n.settingsAiProviderProtocolClaude,
      AiProtocol.gemini => l10n.settingsAiProviderProtocolGemini,
    };
  }

  Widget _buildModelTile(String model) {
    final l10n = L10n.of(context);
    final isDefault = _defaultModel == model;
    final override = _isOpenAi ? _modelProtocols[model] : null;
    final protocol =
        override == null ? _selectedProtocol : AiProtocol.fromCode(override);
    final limit = _changedLimits.contains(model)
        ? _contextLimits[model] ?? AiContextWindow.defaultLimit
        : AiContextWindow.forProvider(_original.copyWith(
            model: model,
            protocol: protocol,
            url: _urlController.text.trim(),
          )).limit;
    return ListTile(
      key: ValueKey('model:$model'),
      onTap: () => _editContextLimit(model, limit),
      contentPadding: EdgeInsets.zero,
      leading: IconButton(
        icon: Icon(isDefault ? Icons.star_rounded : Icons.star_border_rounded),
        tooltip: isDefault
            ? l10n.settingsAiProviderDefault
            : l10n.settingsAiProviderSetDefault,
        color: isDefault ? Theme.of(context).colorScheme.primary : null,
        onPressed: () => setState(() {
          _defaultModel = model;
          _defaultChanged = true;
          _isModified = true;
        }),
      ),
      title: Text(model),
      subtitle: Text([
        if (override != null) l10n.aiProtocolOverride,
        _protocolLabel(protocol),
        '$limit tokens',
      ].join('\n')),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: l10n.aiCatalogTest,
            onPressed: () => _testModel(model),
            icon: const Icon(Icons.play_arrow_outlined),
          ),
          PopupMenuButton<_ModelAction>(
            onSelected: (action) {
              if (action == _ModelAction.contextLimit) {
                _editContextLimit(model, limit);
                return;
              }
              if (action == _ModelAction.remove) {
                _removeModel(model);
                return;
              }
              setState(() {
                if (action == _ModelAction.inherit) {
                  _modelProtocols.remove(model);
                } else {
                  _modelProtocols[model] = action == _ModelAction.chat
                      ? AiProtocol.openai.code
                      : AiProtocol.responses.code;
                }
                _isModified = true;
              });
            },
            itemBuilder: (_) => [
              if (_isOpenAi) ...[
                CheckedPopupMenuItem(
                  value: _ModelAction.inherit,
                  checked: override == null,
                  child: Text(l10n.aiCatalogInherit),
                ),
                CheckedPopupMenuItem(
                  value: _ModelAction.chat,
                  checked: override == AiProtocol.openai.code,
                  child: Text(l10n.aiCatalogChat),
                ),
                CheckedPopupMenuItem(
                  value: _ModelAction.responses,
                  checked: override == AiProtocol.responses.code,
                  child: Text(l10n.aiCatalogResponses),
                ),
                const PopupMenuDivider(),
              ],
              PopupMenuItem(
                value: _ModelAction.contextLimit,
                child: Text(l10n.chatCompactBudget),
              ),
              PopupMenuItem(
                value: _ModelAction.remove,
                child: Text(l10n.commonRemove),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _editContextLimit(String model, int current) async {
    final l = L10n.of(context);
    final field = GlobalKey<FormFieldState<String>>();
    final value = await showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.chatCompactBudget),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(model, style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 12),
            TextFormField(
              key: field,
              initialValue: current.toString(),
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                suffixText: 'tokens',
                errorMaxLines: 3,
                border: OutlineInputBorder(),
              ),
              validator: (raw) {
                final tokens = int.tryParse(raw?.trim() ?? '', radix: 10);
                return tokens != null && isValidContextLimit(tokens)
                    ? null
                    : l.aiContextInvalid;
              },
            ),
            const SizedBox(height: 12),
            Text(l.aiContextHint,
                style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 8),
            Text(l.aiContextEstimate),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () =>
                Navigator.pop(context, AiContextWindow.defaultLimit),
            child: Text(l.commonReset),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.commonCancel),
          ),
          FilledButton(
            onPressed: () {
              if (field.currentState!.validate()) {
                Navigator.pop(context,
                    int.parse(field.currentState!.value!.trim(), radix: 10));
              }
            },
            child: Text(l.commonSave),
          ),
        ],
      ),
    );
    if (!mounted || value == null) return;
    setState(() {
      _changedLimits.add(model);
      _contextLimits[model] = value;
      _isModified = true;
    });
  }

  Future<void> _addModels() async {
    final ids =
        await showModelPickerDialog(context: context, provider: _draft());
    if (!mounted || ids == null || ids.isEmpty) return;
    setState(() {
      _models.addAll(ids);
      if (_defaultModel.isEmpty) {
        _defaultModel = ids.first;
        _defaultChanged = true;
      }
      _isModified = true;
    });
  }

  Future<void> _removeModel(String model) async {
    final l10n = L10n.of(context);
    final next = _models.where((id) => id != model).firstOrNull;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(l10n.commonRemove),
        content: Text([
          l10n.aiCatalogRemove(model),
          if (_defaultModel == model && next != null)
            l10n.aiCatalogNextDefault(next),
        ].join('\n')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.commonCancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.commonRemove),
          ),
        ],
      ),
    );
    if (!mounted || confirm != true) return;
    setState(() {
      _models.remove(model);
      _modelProtocols.remove(model);
      _contextLimits.remove(model);
      _changedLimits.add(model);
      if (_defaultModel == model) {
        _defaultModel = next ?? '';
        _defaultChanged = true;
      }
      _isModified = true;
    });
  }

  Widget _buildApiKeyTile(AiApiKey apiKey, int index) {
    final l10n = L10n.of(context);
    final obscureKey = !_visibleKeyIds.contains(apiKey.id);

    return FilledContainer(
      key: ValueKey('key:${apiKey.id}'),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    apiKey.label?.isNotEmpty == true
                        ? apiKey.label!
                        : 'API Key ${index + 1}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                Switch(
                  value: apiKey.enabled,
                  onChanged: (value) {
                    setState(() {
                      _apiKeys[index] = apiKey.copyWith(enabled: value);
                      _isModified = true;
                    });
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () => _deleteApiKey(index),
                  tooltip: l10n.commonDelete,
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextFormField(
              initialValue: apiKey.key,
              obscureText: obscureKey,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: Icon(
                      obscureKey ? Icons.visibility_off : Icons.visibility),
                  onPressed: () {
                    setState(() {
                      if (obscureKey) {
                        _visibleKeyIds.add(apiKey.id);
                      } else {
                        _visibleKeyIds.remove(apiKey.id);
                      }
                    });
                  },
                ),
              ),
              onChanged: (value) {
                setState(() {
                  _apiKeys[index] = apiKey.copyWith(key: value);
                  _isModified = true;
                });
              },
            ),
          ],
        ),
      ),
    );
  }

  void _addApiKey() {
    final l10n = L10n.of(context);
    var label = '';
    var key = '';

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(l10n.settingsAiProviderAddKey),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              onChanged: (value) => label = value.trim(),
              decoration: InputDecoration(
                labelText: l10n.settingsAiProviderKeyLabel,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              onChanged: (value) => key = value.trim(),
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'API Key',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.commonCancel),
          ),
          TextButton(
            onPressed: () {
              if (key.isNotEmpty) {
                setState(() {
                  _apiKeys.add(AiApiKey(
                    id: const Uuid().v4(),
                    key: key,
                    label: label.isEmpty ? null : label,
                    createdAt: DateTime.now(),
                  ));
                  _isModified = true;
                });
                Navigator.pop(context);
              }
            },
            child: Text(l10n.commonConfirm),
          ),
        ],
      ),
    );
  }

  Future<void> _deleteApiKey(int index) async {
    final l10n = L10n.of(context);
    final remaining = _apiKeys.indexed
        .where((entry) =>
            entry.$1 != index &&
            entry.$2.enabled &&
            entry.$2.key.trim().isNotEmpty)
        .length;
    final label = _apiKeys[index].label;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(l10n.commonDelete),
        content: Text([
          label?.isNotEmpty == true ? label! : 'API Key ${index + 1}',
          '${l10n.aiRemainingKeys} · $remaining',
          if (remaining == 0) l10n.settingsAiProviderNoValidKeys,
        ].join('\n')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.commonDelete),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      setState(() {
        _visibleKeyIds.remove(_apiKeys.removeAt(index).id);
        _isModified = true;
      });
    }
  }

  AiProvider _draft() {
    final latest =
        ref.read(aiProvidersProvider.notifier).getProviderById(_original.id);
    return (latest ?? _original).copyWith(
      title: _nameController.text.trim(),
      url: _urlController.text.trim(),
      protocol: _selectedProtocol,
      apiKeys: List.of(_apiKeys),
      // Editing keys or adding models must not turn a missing synced model
      // into an available local one. Only the star selects a new default.
      model: _defaultChanged
          ? _defaultModel
          : _models.contains(_original.model)
              ? _original.model
              : '',
      models: List.of(_models),
      modelProtocols: _isOpenAi ? Map.of(_modelProtocols) : const {},
      modelContextLimits: Map.of(_contextLimits),
    );
  }

  void _saveProvider() {
    if (CloudAi.active) return;
    final l10n = L10n.of(context);
    final provider = _draft();
    if (provider.title.isEmpty || !validServiceAddress(provider.url)) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l10n.commonFailed)));
      return;
    }

    final notifier = ref.read(aiProvidersProvider.notifier);
    try {
      final String id;
      if (widget.providerId == null) {
        id = notifier.addProvider(provider);
      } else {
        id = provider.id;
        notifier.updateProvider(provider, defaultModelChanged: _defaultChanged);
      }
      for (final model in _changedLimits) {
        AiContextWindow.saveLocalLimit(id, model, _contextLimits[model]);
      }
    } on FormatException {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.commonFailed)),
      );
      return;
    }
    Navigator.pop(context);
  }

  Future<void> _testModel(String model) async {
    if (CloudAi.active) return;
    final l10n = L10n.of(context);
    final draft = _draft();
    if (!validServiceAddress(draft.url) || !draft.hasValidKey) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.aiCatalogMissing)),
      );
      return;
    }

    // Test only this draft. Don't save it or interrupt another active stream.
    final runner = CancelableLangchainRunner(
        responseIdleTimeout: const Duration(seconds: 30));
    final stream = testAiProviderModel(draft, model, runner);
    try {
      await showDialog<void>(
        context: context,
        builder: (context) => StreamBuilder<String>(
          stream: stream,
          builder: (context, snapshot) {
            final done = snapshot.hasError ||
                snapshot.connectionState == ConnectionState.done;
            final success = !snapshot.hasError &&
                parseReasoningContent(snapshot.data ?? '')
                    .answerTimeline
                    .any((entry) => entry.text?.trim().isNotEmpty == true);
            return AlertDialog(
              scrollable: true,
              title: Text(model),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (!done)
                    const LinearProgressIndicator()
                  else
                    Text(success
                        ? l10n.commonSuccess
                        : switch (snapshot.error) {
                            TimeoutException() ||
                            AiFailure.timeout =>
                              l10n.aiCatalogTestTimeout,
                            final AiFailure failure =>
                              '${l10n.aiCatalogTestFailed}\n${failure.label(l10n)}',
                            _ => l10n.aiCatalogTestFailed,
                          }),
                  const SizedBox(height: 8),
                  Text(l10n.aiTestScope),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(done ? l10n.commonOk : l10n.commonCancel),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      runner.cancel();
    }
  }
}
