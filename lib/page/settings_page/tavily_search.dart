import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:flutter/material.dart';

class TavilySearchPage extends StatefulWidget {
  const TavilySearchPage({super.key});

  @override
  State<TavilySearchPage> createState() => _TavilySearchPageState();
}

class _TavilySearchPageState extends State<TavilySearchPage> {
  final _form = GlobalKey<FormState>();
  final _local = TavilySettings.load(localOnly: true);
  late final _url = TextEditingController(text: _local.url);
  late final _key = TextEditingController(text: _local.apiKey);
  late bool _localEnabled = _local.enabled;
  var _current = TavilySettings.load();
  late bool _enabled = _current.enabled;
  bool _saving = false;
  bool _testing = false;
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    CloudServiceProfile.changes.addListener(_refresh);
  }

  void _refresh() {
    final next = TavilySettings.load();
    setState(() {
      if (next.cloudScope == _current.cloudScope) return;
      if (_current.cloudScope == null) _localEnabled = _enabled;
      _current = next;
      _enabled = next.cloudScope == null ? _localEnabled : next.enabled;
      _revision++;
      _testing = _saving = false;
    });
  }

  TavilySettings get _config => TavilySettings(
        enabled: _enabled,
        cloudScope: _current.cloudScope,
        cloudHasKey: _current.cloudHasKey,
        url: _current.cloudScope == null ? _url.text.trim() : _current.url,
        apiKey: _current.cloudScope == null ? _key.text.trim() : '',
      );

  @override
  void dispose() {
    CloudServiceProfile.changes.removeListener(_refresh);
    _url.dispose();
    _key.dispose();
    super.dispose();
  }

  Future<void> _test() async {
    final revision = _revision;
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
    if (!mounted || revision != _revision) return;
    setState(() => _testing = false);
    if (config.url != _config.url || config.apiKey != _config.apiKey) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(success ? l.commonSuccess : l.tavilyFailed)),
    );
  }

  Future<void> _save() async {
    final revision = _revision;
    if (!_form.currentState!.validate()) return;
    setState(() => _saving = true);
    try {
      final saved = await _config.save();
      if (saved && mounted && revision == _revision) {
        Navigator.of(context).pop();
        return;
      }
    } catch (_) {
      // Storage errors may include the credential. Never display them.
    }
    if (!mounted || revision != _revision) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(L10n.of(context).commonFailed)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final cloud = _current.cloudScope != null;
    final problem = !cloud
        ? null
        : CloudServiceProfile.changed('search')
            ? l.cloudServicesChanged
            : !CloudServiceProfile.available('search')
                ? l.cloudServicesFailed
                : !_current.validKey || _current.endpoint == null
                    ? l.cloudServicesUnavailable
                    : null;
    return Scaffold(
      appBar: AppBar(
        title: Text(l.tavilyTitle),
        actions: [
          TextButton(
            onPressed: _saving || _testing || (problem != null && _enabled)
                ? null
                : _save,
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
                // Withdrawing permission must also work while sync is paused.
                onChanged: problem != null && !_enabled
                    ? null
                    : (value) => setState(() => _enabled = value),
              ),
              Text(l.tavilyPrivacy,
                  style: Theme.of(context).textTheme.bodyMedium),
              const SizedBox(height: 24),
              if (cloud) ...[
                Text(problem ?? l.cloudServicesManaged),
                if (_current.endpoint case final endpoint?)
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
