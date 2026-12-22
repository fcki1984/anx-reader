import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/translate/ai.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/service/translate/translation_template.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:flutter/material.dart';

Future<bool?> showTranslationTemplate(BuildContext context) =>
    Navigator.push<bool>(context,
        MaterialPageRoute(builder: (_) => const TranslationTemplatePage()));

class TranslationTemplatePage extends StatefulWidget {
  const TranslationTemplatePage({super.key});

  @override
  State<TranslationTemplatePage> createState() =>
      _TranslationTemplatePageState();
}

class _TranslationTemplatePageState extends State<TranslationTemplatePage> {
  final _extra = TextEditingController(text: Prefs().translationRequirements);
  late final TextEditingController _sample;
  late LangListEnum _target;
  Stream<String>? _preview;

  @override
  void initState() {
    super.initState();
    final prefs = Prefs();
    _target = prefs.fullTextTranslateService == TranslateService.ai
        ? prefs.fullTextTranslateTo
        : prefs.translateTo;
    if (_target == LangListEnum.auto) _target = LangListEnum.english;
    _sample = TextEditingController(
      text: _target == LangListEnum.english
          ? '安娜抬头看了看钟。\n“已经 8:30 了？”'
          : 'Anna looked at the clock.\n“Is it 8:30 already?”',
    );
  }

  @override
  void dispose() {
    _extra.dispose();
    _sample.dispose();
    super.dispose();
  }

  void _test() {
    FocusScope.of(context).unfocus();
    late final Stream<String> preview;
    preview = AiTranslateProvider(
      template: TranslationTemplate(_extra.text),
      isCurrent: () => mounted && _preview == preview,
    ).translateStream(_sample.text, LangListEnum.auto, _target,
        isFullText: true);
    setState(() => _preview = preview);
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final providers = loadAiProviders();
    final service = resolveAiProvider(providers, AiScenario.translate);
    final issue = aiScenarioIssue(l, providers, AiScenario.translate);
    final configured = service != null && issue == null;
    return Scaffold(
      appBar: AppBar(
        title: Text(l.translationTemplate),
        actions: [
          TextButton(
            onPressed: () {
              Prefs().translationRequirements = _extra.text;
              Navigator.pop(context, true);
            },
            child: Text(l.commonSave),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(l.translationTemplateScope),
                  const SizedBox(height: 12),
                  Text(l.translationTemplateRules,
                      style: theme.textTheme.bodyLarge),
                  const SizedBox(height: 20),
                  TextField(
                    controller: _extra,
                    minLines: 3,
                    maxLines: 10,
                    onChanged: (_) => setState(() => _preview = null),
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      labelText: l.translationTemplateExtra,
                      hintText: l.translationTemplateExample,
                      alignLabelWithHint: true,
                    ),
                  ),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: TextButton.icon(
                      onPressed: () => setState(() {
                        _extra.clear();
                        _preview = null;
                      }),
                      icon: const Icon(Icons.restore),
                      label: Text(l.cssRestoreDefault),
                    ),
                  ),
                  const Divider(),
                  Text(
                      configured
                          ? '${service.title} · ${service.model}'
                          : issue ?? l.aiServiceNotConfigured,
                      style: theme.textTheme.titleSmall),
                  if (!configured)
                    TextButton(
                        onPressed: () async {
                          await showAiScenarioSettings(
                              context, AiScenario.translate);
                          if (mounted) setState(() {});
                        },
                        child: Text(l.aiSceneRoutingTitle)),
                  const SizedBox(height: 8),
                  Text(l.translationTemplatePreview,
                      style: theme.textTheme.bodySmall),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _sample,
                    minLines: 2,
                    maxLines: 6,
                    onChanged: (_) => setState(() => _preview = null),
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      labelText: l.settingsTranslateFrom,
                    ),
                  ),
                  const SizedBox(height: 8),
                  DropdownButtonFormField<LangListEnum>(
                    initialValue: _target,
                    isExpanded: true,
                    decoration:
                        InputDecoration(labelText: l.settingsTranslateTo),
                    items: [
                      for (final lang in LangListEnum.values)
                        if (lang != LangListEnum.auto)
                          DropdownMenuItem(
                              value: lang, child: Text(lang.nativeName)),
                    ],
                    onChanged: (lang) => setState(() {
                      _target = lang!;
                      _preview = null;
                    }),
                  ),
                  const SizedBox(height: 12),
                  if (EnvVar.isAppStore &&
                      Prefs().shouldShowHint(HintKey.aiDataSharingConsent)) ...[
                    Text(l.inlineCompanionConsent),
                    TextButton(
                      onPressed: () => setState(() => Prefs()
                          .setShowHint(HintKey.aiDataSharingConsent, false)),
                      child: Text(l.aiDataSharingAgree),
                    ),
                  ] else
                    StreamBuilder<String>(
                      key: ObjectKey(_preview),
                      stream: _preview,
                      builder: (context, result) {
                        final loading = _preview != null &&
                            result.connectionState != ConnectionState.done;
                        final text = result.data?.trim() ?? '';
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            FilledButton.tonalIcon(
                              icon: const Icon(Icons.translate),
                              onPressed: configured &&
                                      !loading &&
                                      _sample.text.trim().isNotEmpty
                                  ? _test
                                  : null,
                              label: Text(l.translationTemplateTest),
                            ),
                            const SizedBox(height: 12),
                            if (loading) const LinearProgressIndicator(),
                            if (result.hasError ||
                                (_preview != null && !loading && text.isEmpty))
                              Text(l.selectionTranslateFailed,
                                  style:
                                      TextStyle(color: theme.colorScheme.error))
                            else if (text.isNotEmpty)
                              SelectableText(text,
                                  style: theme.textTheme.bodyLarge),
                          ],
                        );
                      },
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
