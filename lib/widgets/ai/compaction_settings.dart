import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/widgets/ai/cloud_model_choices.dart';
import 'package:flutter/material.dart';

class CompactionSettingsPage extends StatefulWidget {
  const CompactionSettingsPage({super.key, this.chat});

  final AiProvider? chat;

  @override
  State<CompactionSettingsPage> createState() => _CompactionSettingsPageState();
}

class _CompactionSettingsPageState extends State<CompactionSettingsPage> {
  final _form = GlobalKey<FormState>();
  final _initial = CompactionOptions.read();
  final _scope = CloudAi.scope;
  final _providers = loadAiProviders();
  late final _chat =
      widget.chat ?? resolveAiProvider(_providers, AiScenario.chat);
  late bool? _enabled = _initial.enabled;
  late bool _recall = _initial.recall;
  late AiReasoningEffort _effort = _initial.effort;
  late AiRoute? _route = _initial.followDefault
      ? cloudOptionalRoute('compression')
      : _initial.route;
  late bool _useConversation = _initial.useConversation;
  final _template = TextEditingController();
  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _template.text = _initial.template.isEmpty
          ? L10n.of(context).compactDefaultTemplate
          : _initial.template;
      _initialized = true;
    }
  }

  late final _numbers = [
    _initial.trigger,
    _initial.release,
    _initial.recent,
    _initial.output,
    _initial.material,
    _initial.batch,
    _initial.retries,
    _initial.timeout,
    _initial.concurrency,
  ].map((v) => TextEditingController(text: v.toString())).toList();

  @override
  void dispose() {
    _template.dispose();
    for (final controller in _numbers) {
      controller.dispose();
    }
    super.dispose();
  }

  double _percent(int i) =>
      double.tryParse(_numbers[i].text.replaceAll(',', '.')) ?? 0;

  CompactionOptions get _config {
    int number(int index) => int.tryParse(_numbers[index].text) ?? 0;
    return CompactionOptions(
      enabled: _enabled,
      route: _route,
      useConversation: _useConversation,
      effort: _effort,
      trigger: _percent(0),
      release: _percent(1),
      recent: number(2),
      output: number(3),
      material: number(4),
      batch: number(5),
      retries: number(6),
      timeout: number(7),
      concurrency: number(8),
      recall: _recall,
      template: _template.text == L10n.of(context).compactDefaultTemplate
          ? ''
          : _template.text.trim(),
    );
  }

  Future<void> _save() async {
    if (!_form.currentState!.validate()) return;
    final ok = _scope == CloudAi.scope && await _config.save();
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context);
    } else {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(L10n.of(context).commonFailed)));
    }
  }

  Widget _number(int index, String label) {
    final decimal = index < 2;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: TextFormField(
        controller: _numbers[index],
        onChanged: (_) => setState(() {}),
        keyboardType: TextInputType.numberWithOptions(decimal: decimal),
        decoration: InputDecoration(labelText: label, errorMaxLines: 3),
        validator: (text) {
          if (decimal) {
            if (_percent(1) > 0 &&
                _percent(1) < _percent(0) &&
                _percent(0) <= 100) {
              return null;
            }
            return L10n.of(context).compactRatioError;
          }
          final min = switch (index) { 4 => 1024, 6 => 0, _ => 1 };
          final value = int.tryParse(text ?? '');
          if (value == null || value < min || index == 8 && value > 10) {
            return index == 8 ? '1 – 10' : '≥ $min';
          }
          return null;
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final config = _config;
    final chat = _chat;
    final window = chat == null ? null : AiContextWindow.forProvider(chat);
    final model = config.model(chat);
    final budget = model == null ? null : config.budgetFor(model);
    final hint = Theme.of(context).textTheme.bodySmall;
    const followChat = AiRoute(providerId: '', model: '');
    final shared = cloudTaskManaged('compression');
    final defaultRoute = cloudOptionalRoute('compression');
    const unavailable = AiRoute(providerId: '', model: 'missing');
    final models = cloudModelChoices(
        l,
        {
          for (final provider
              in _providers.where((p) => p.enabled && CloudAi.available(p)))
            for (final model in provider.availableModels)
              AiRoute(providerId: provider.id, model: model):
                  aiModelLabel(_providers, provider, model),
        },
        defaultRoute,
        managed: shared);
    if (_route != null && !models.containsKey(_route)) {
      models[_route!] = '${l.aiServiceNotConfigured} · ${_route!.model}';
    }
    final labels = [
      l.compactTrigger,
      l.compactRelease,
      l.compactRecent,
      l.compactOutput,
      l.compactMaterial,
      l.compactBatch,
      l.compactRetries,
      l.compactTimeout,
      l.compactConcurrency,
    ];
    return Scaffold(
      appBar: AppBar(
        title: Text(l.compactSettings),
        actions: [TextButton(onPressed: _save, child: Text(l.commonSave))],
      ),
      body: SafeArea(
        child: Form(
          key: _form,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l.chatCompactAuto),
                value:
                    _enabled ?? (_chat != null && _initial.automaticFor(_chat)),
                onChanged: (v) => setState(() => _enabled = v),
              ),
              Text(l.chatCompactHint),
              const SizedBox(height: 12),
              DropdownButtonFormField<AiRoute>(
                isExpanded: true,
                initialValue: config.followDefault
                    ? (defaultRoute ?? unavailable)
                    : _route ?? followChat,
                decoration: InputDecoration(
                    labelText: l.compactModel,
                    errorText: _route?.endpoint != null &&
                            model == null &&
                            models.containsKey(_route)
                        ? l.aiSessionTargetChanged
                        : null,
                    errorMaxLines: 3),
                itemHeight: null,
                items: [
                  DropdownMenuItem(
                      value: followChat, child: Text(l.aiTitleDefault)),
                  if (shared && defaultRoute == null)
                    DropdownMenuItem(
                        value: unavailable,
                        enabled: false,
                        child: Text(
                            '${l.aiCloudTaskDefault} · ${l.aiServiceNotConfigured}')),
                  for (final entry in models.entries)
                    DropdownMenuItem(
                        value: entry.key,
                        child: Text(entry.value,
                            maxLines: 3, overflow: TextOverflow.ellipsis)),
                ],
                onChanged: (value) => setState(() {
                  _useConversation = value == followChat;
                  _route = _useConversation ? null : value?.bind(_providers);
                }),
              ),
              if (!config.followDefault)
                DropdownButtonFormField<AiReasoningEffort>(
                  key: ValueKey(_route),
                  initialValue: _effort,
                  decoration: InputDecoration(
                      labelText: l.settingsAiProviderReasoningEffort),
                  items: [
                    for (final effort in AiReasoningEffort.values)
                      DropdownMenuItem(
                          value: effort,
                          child: Text(switch (effort) {
                            AiReasoningEffort.auto =>
                              l.settingsAiProviderReasoningEffortAuto,
                            AiReasoningEffort.low =>
                              l.settingsAiProviderReasoningEffortLow,
                            AiReasoningEffort.medium =>
                              l.settingsAiProviderReasoningEffortMedium,
                            AiReasoningEffort.high =>
                              l.settingsAiProviderReasoningEffortHigh,
                          })),
                  ],
                  onChanged: (value) => setState(() => _effort = value!),
                ),
              Text(
                  config.followDefault
                      ? l.cloudServicesManaged
                      : l.aiEffortHint,
                  style: Theme.of(context).textTheme.bodySmall),
              for (var i = 0; i < 3; i++) _number(i, labels[i]),
              if (chat != null && window != null) ...[
                if (config.valid) ...[
                  Text(l.compactChatEstimate(
                      window.limit,
                      chat.model,
                      config.targetAt(window.limit),
                      config.triggerAt(window.limit))),
                  if (config.triggerAt(window.limit) > window.inputTokens)
                    Text(l.compactTriggerRisk,
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error)),
                ],
                Text(l.compactRecentRisk(window.inputTokens), style: hint),
              ] else
                Text(l.aiServiceNotConfigured),
              Text(l.chatCompactWhen, style: hint),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l.compactRecall),
                value: _recall,
                onChanged: (v) => setState(() => _recall = v),
              ),
              if (model == null || !CloudAi.available(model))
                Text(l.aiSceneUnavailable)
              else if (budget != null && config.valid)
                Text(l.compactBudgetEstimate(
                    budget.limit, budget.material, model.model, budget.output)),
              if (config.valid) ...[
                Text(l.compactBatchHint(config.batch, config.retries),
                    style: hint),
                Text(l.compactLimitsHint(config.concurrency, config.timeout),
                    style: hint),
              ],
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text(l.compactAdvanced),
                maintainState: true,
                children: [
                  for (var i = 3; i < labels.length; i++) _number(i, labels[i]),
                ],
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _template,
                onChanged: (_) => setState(() {}),
                minLines: 4,
                maxLines: 12,
                decoration: InputDecoration(
                  labelText: l.compactTemplate,
                  floatingLabelBehavior: FloatingLabelBehavior.always,
                  hintText: l.compactDefaultTemplate,
                  hintMaxLines: 12,
                  border: const OutlineInputBorder(),
                ),
              ),
              TextButton(
                  onPressed: () =>
                      setState(() => _template.text = l.compactDefaultTemplate),
                  child: Text(l.cssRestoreDefault)),
            ]),
          ),
        ),
      ),
    );
  }
}
