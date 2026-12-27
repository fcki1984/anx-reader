import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:flutter/material.dart';

class TavilySearchPage extends StatefulWidget {
  const TavilySearchPage({super.key});

  @override
  State<TavilySearchPage> createState() => _TavilySearchPageState();
}

class _TavilySearchPageState extends State<TavilySearchPage> {
  final _form = GlobalKey<FormState>();
  final _initial = TavilySettings.load();
  late final _url = TextEditingController(text: _initial.url);
  late final _key = TextEditingController(text: _initial.apiKey);
  late bool _enabled = _initial.enabled;
  bool _saving = false;
  bool _testing = false;

  TavilySettings get _config => TavilySettings(
        enabled: _enabled,
        cloudScope: _initial.cloudScope,
        cloudHasKey: _initial.cloudHasKey,
        url: _url.text.trim(),
        apiKey: _key.text.trim(),
      );

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    super.dispose();
  }

  Future<void> _test() async {
    final config = _config;
    final l = L10n.of(context);
    if (!_form.currentState!.validate()) return;
    if (!config.validKey) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l.tavilyMissingKey)),
      );
      return;
    }
    setState(() => _testing = true);
    var success = false;
    try {
      await TavilySearchTool.testConnection(config);
      success = true;
    } catch (_) {
      // Service errors can contain private response data.
    }
    if (!mounted) return;
    setState(() => _testing = false);
    if (config.url != _config.url || config.apiKey != _config.apiKey) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(success ? l.commonSuccess : l.tavilyFailed)),
    );
  }

  Future<void> _save() async {
    if (!_form.currentState!.validate()) return;
    setState(() => _saving = true);
    try {
      final saved = await _config.save();
      if (saved && mounted) {
        Navigator.of(context).pop();
        return;
      }
    } catch (_) {
      // Storage errors may include the credential. Never display them.
    }
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(L10n.of(context).commonFailed)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(l.tavilyTitle),
        actions: [
          TextButton(
            onPressed: _saving || _testing ? null : _save,
            child: Text(l.commonSave),
          ),
        ],
      ),
      body: SafeArea(
        child: Form(
          key: _form,
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(l.tavilyEnable),
                value: _enabled,
                onChanged: (value) => setState(() => _enabled = value),
              ),
              Text(l.tavilyPrivacy,
                  style: Theme.of(context).textTheme.bodyMedium),
              const SizedBox(height: 24),
              if (_initial.cloudScope != null) ...[
                Text(l.cloudServicesManaged),
                if (_initial.endpoint case final endpoint?)
                  Text('${l.tavilyRecipient}  ${endpoint.authority}'),
              ] else ...[
                TextFormField(
                  controller: _url,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: l.tavilyUrl,
                    hintText: TavilySettings.defaultUrl,
                    border: const OutlineInputBorder(),
                    errorMaxLines: 4,
                  ),
                  onChanged: (value) {
                    // A saved key must never follow a change of service.
                    _key.clear();
                    setState(() => _enabled = false);
                  },
                  validator: (_) =>
                      _config.endpoint == null ? l.tavilyInvalidUrl : null,
                ),
                const SizedBox(height: 6),
                if (_config.endpoint case final endpoint?)
                  Text('${l.tavilyRecipient}  ${endpoint.authority}'),
                Text(l.serviceAddressKeyWarning,
                    style: Theme.of(context).textTheme.bodySmall),
                const SizedBox(height: 18),
                TextFormField(
                  controller: _key,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: l.tavilyKey,
                    border: const OutlineInputBorder(),
                    errorMaxLines: 3,
                  ),
                  validator: (_) =>
                      _enabled && !_config.validKey ? l.tavilyMissingKey : null,
                ),
                const SizedBox(height: 18),
                Text(l.tavilyTestHint,
                    style: Theme.of(context).textTheme.bodySmall),
                OutlinedButton(
                  onPressed: _saving || _testing ? null : _test,
                  child: Text(l.commonTest),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
