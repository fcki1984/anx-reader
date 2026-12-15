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

  TavilySettings get _config => TavilySettings(
        enabled: _enabled,
        url: _url.text.trim(),
        apiKey: _key.text.trim(),
      );

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    super.dispose();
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
            onPressed: _saving ? null : _save,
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
                  if (_key.text == _initial.apiKey &&
                      value.trim() != _initial.url) {
                    _key.clear();
                  }
                },
                validator: (_) => _enabled && _config.endpoint == null
                    ? l.tavilyInvalidUrl
                    : null,
              ),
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
            ],
          ),
        ),
      ),
    );
  }
}
