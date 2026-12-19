import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/network/certificate_trust.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:flutter/material.dart';

class CertificateTrustPage extends StatefulWidget {
  const CertificateTrustPage({super.key});

  @override
  State<CertificateTrustPage> createState() => _CertificateTrustPageState();
}

class _CertificateTrustPageState extends State<CertificateTrustPage> {
  late final TextEditingController _urlController;
  List<_TrustService> _services = [];
  bool _servicesLoaded = false;
  String? _selectedServiceId;
  CertificatePreview? _preview;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _urlController = TextEditingController()..addListener(_clearPreview);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_servicesLoaded) return;
    _services = _loadServices();
    _selectedServiceId = _services.firstOrNull?.id;
    _urlController.text = _services.firstOrNull?.url ?? '';
    _servicesLoaded = true;
  }

  @override
  void dispose() {
    _urlController
      ..removeListener(_clearPreview)
      ..dispose();
    super.dispose();
  }

  List<_TrustService> _loadServices() {
    final services = <_TrustService>[];
    final webdavUrl = Prefs().getSyncInfo(SyncProtocol.webdav)['url'];
    services.add(_TrustService(
      id: 'webdav',
      label: L10n.of(context).certificateTrustWebdav,
      url: _httpsOrigin(webdavUrl?.toString()),
    ));
    for (final AiProvider provider in loadAiProviders()) {
      // Only providers whose clients install this service-scoped callback are
      // offered. Anthropic and Gemini SDK clients remain strict.
      if (provider.protocol != AiProtocol.openai &&
          provider.protocol != AiProtocol.responses) {
        continue;
      }
      services.add(_TrustService(
        id: 'ai-provider:${provider.id}',
        label: '${L10n.of(context).certificateTrustAi} · ${provider.title}',
        url: _httpsOrigin(provider.url),
      ));
    }
    final tavily = TavilySettings.load();
    services.add(_TrustService(
      id: 'tavily-search',
      label: L10n.of(context).certificateTrustTavily,
      url: _httpsOrigin(tavily.url),
    ));
    return services;
  }

  static String _httpsOrigin(String? raw) {
    final uri = Uri.tryParse(raw?.trim() ?? '');
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return '';
    return Uri(scheme: 'https', host: uri.host, port: uri.port).toString();
  }

  void _clearPreview() {
    if (_preview != null && mounted) setState(() => _preview = null);
  }

  void _selectService(String? id) {
    if (id == null) return;
    final service = _services.firstWhere((item) => item.id == id);
    setState(() {
      _selectedServiceId = id;
      _preview = null;
      _urlController.removeListener(_clearPreview);
      _urlController.text = service.url;
      _urlController.addListener(_clearPreview);
    });
  }

  Future<void> _previewCertificate() async {
    final url = _urlController.text.trim();
    setState(() {
      _loading = true;
      _preview = null;
    });
    try {
      final preview = await CertificateTrustService.preview(url);
      if (!mounted) return;
      setState(() => _preview = preview);
    } on FormatException {
      _showMessage(L10n.of(context).certificateTrustInvalidUrl);
    } catch (_) {
      _showMessage(L10n.of(context).certificateTrustPreviewFailed);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _confirmTrust() async {
    final preview = _preview;
    final serviceId = _selectedServiceId;
    if (preview == null || serviceId == null) return;
    setState(() => _loading = true);
    try {
      await CertificateTrustService.confirm(
        serviceId: serviceId,
        preview: preview,
      );
      CertificateTrustService.closeClients(serviceId);
      if (serviceId == 'webdav') {
        SyncClientFactory.initializeCurrentClient();
      }
      if (!mounted) return;
      setState(() => _preview = null);
      _showMessage(L10n.of(context).certificateTrustSaved);
    } catch (_) {
      _showMessage(L10n.of(context).certificateTrustSaveFailed);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _revoke(
      ({String serviceId, String httpsUrl, String sha256}) entry) async {
    try {
      await CertificateTrustService.revoke(
        serviceId: entry.serviceId,
        httpsUrl: entry.httpsUrl,
      );
      // Close keep-alive sockets accepted before this revocation took effect.
      if (entry.serviceId == 'webdav') {
        SyncClientFactory.initializeCurrentClient();
      }
      if (mounted) setState(() {});
    } catch (_) {
      if (mounted) {
        _showMessage(L10n.of(context).certificateTrustRevokeFailed);
      }
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  String _serviceLabel(String serviceId) {
    for (final service in _services) {
      if (service.id == serviceId) return service.label;
    }
    if (serviceId.startsWith('ai-provider:')) {
      return L10n.of(context).certificateTrustAi;
    }
    return serviceId == 'webdav'
        ? L10n.of(context).certificateTrustWebdav
        : L10n.of(context).certificateTrustTavily;
  }

  String _formatFingerprint(String fingerprint) => RegExp(r'.{1,4}')
      .allMatches(fingerprint.toUpperCase())
      .map((match) => match.group(0)!)
      .join(' ');

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final entries = CertificateTrustService.entries;
    final selected =
        _services.where((s) => s.id == _selectedServiceId).firstOrNull;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.certificateTrustTitle)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(l10n.certificateTrustSingleDevice),
          const SizedBox(height: 16),
          Text(l10n.certificateTrustAdd,
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue: _selectedServiceId,
            decoration:
                InputDecoration(labelText: l10n.certificateTrustService),
            items: [
              for (final service in _services)
                DropdownMenuItem(value: service.id, child: Text(service.label)),
            ],
            onChanged: _loading ? null : _selectService,
          ),
          const SizedBox(height: 8),
          TextFormField(
            key: ValueKey(_selectedServiceId),
            controller: _urlController,
            enabled: !_loading,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: l10n.certificateTrustSiteUrl,
              helperText: l10n.certificateTrustFingerprintHelp,
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonal(
              onPressed: _loading || selected == null || selected.id.isEmpty
                  ? null
                  : _previewCertificate,
              child: Text(_loading
                  ? l10n.certificateTrustPreviewing
                  : l10n.certificateTrustPreview),
            ),
          ),
          if (_preview case final preview?) ...[
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${preview.host}:${preview.port}'),
                    const SizedBox(height: 8),
                    SelectableText(_formatFingerprint(preview.sha256)),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: _loading ? null : _confirmTrust,
                      child: Text(l10n.certificateTrustConfirm),
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 24),
          Text(l10n.certificateTrustLocal,
              style: Theme.of(context).textTheme.titleMedium),
          if (entries.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(l10n.certificateTrustNone),
            )
          else
            for (final entry in entries)
              Card(
                child: ListTile(
                  title: Text(_serviceLabel(entry.serviceId)),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(entry.httpsUrl),
                      SelectableText(_formatFingerprint(entry.sha256)),
                    ],
                  ),
                  trailing: TextButton(
                    onPressed: _loading ? null : () => _revoke(entry),
                    child: Text(l10n.certificateTrustRevoke),
                  ),
                ),
              ),
        ],
      ),
    );
  }
}

class _TrustService {
  const _TrustService(
      {required this.id, required this.label, required this.url});
  final String id;
  final String label;
  final String url;
}
