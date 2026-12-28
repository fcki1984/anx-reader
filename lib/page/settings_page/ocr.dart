import 'dart:async';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/pdf_ocr/vision_ocr.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/pdf_ocr/mineru.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/rapid_ocr.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/widgets/settings/settings_title.dart';
import 'package:flutter/material.dart';

class OcrSettings extends StatefulWidget {
  const OcrSettings({super.key, this.remoteOnly = false});

  /// The PDF sheet may need credentials for just this job.
  final bool remoteOnly;

  @override
  State<OcrSettings> createState() => _OcrSettingsState();
}

class _OcrSettingsState extends State<OcrSettings> {
  final _local = RapidOcr();
  final _url = TextEditingController();
  final _token = TextEditingController();
  MineruOcr? _test;
  OcrConfig? _saved;
  RapidModelStatus? _status;
  bool _busy = false;
  bool _loadError = false;
  String? _message;
  double? _progress;

  @override
  void initState() {
    super.initState();
    CloudServiceProfile.changes.addListener(_profileChanged);
    _load();
  }

  void _profileChanged() {
    if (mounted) setState(() => _message = null);
  }

  @override
  void dispose() {
    CloudServiceProfile.changes.removeListener(_profileChanged);
    _test?.dispose();
    unawaited(_local.dispose());
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final config = await OcrStore.readConfig();
      if (!mounted) return;
      _url.text = config.url;
      _token.text = config.token;
      setState(() {
        _saved = config;
        _loadError = false;
      });
      if (config.engine == OcrEngine.local && !widget.remoteOnly) {
        await _checkModel();
      }
    } catch (_) {
      if (mounted) setState(() => _loadError = true);
    }
  }

  Future<void> _run(String error, Future<String?> Function() task) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    String? message;
    try {
      message = await task();
    } catch (_) {
      message = error;
    } finally {
      if (mounted) {
        setState(() {
          _message = message;
          _progress = null;
          _busy = false;
        });
      }
    }
  }

  Future<void> _save({OcrEngine? engine}) async {
    if (engine == null && MineruOcr.cloudUrl != null) return;
    final l = L10n.of(context);
    final config = _saved!;
    // Switching the default does not silently commit unfinished credentials.
    final next = (
      engine: engine ?? config.engine,
      url: engine == null ? _url.text.trim() : config.url,
      token: engine == null ? _token.text.trim() : config.token,
    );
    await _run(l.ocrSettingsSaveError, () async {
      if (engine == null &&
          !MineruOcr.validConfig(
              url: next.url, token: next.token, requireToken: false)) {
        return l.pdfOcrConfigError;
      }
      await OcrStore.saveConfig(
          url: next.url, token: next.token, engine: next.engine);
      _saved = next;
      return engine == null ? l.commonSaved : null;
    });
    if (mounted &&
        _saved!.engine == OcrEngine.local &&
        !widget.remoteOnly &&
        _status == null) {
      await _checkModel();
    }
  }

  Future<void> _checkModel({bool announce = false}) {
    final l = L10n.of(context);
    return _run(l.ocrSettingsModelError, () async {
      _status = await _local.checkForUpdate();
      if (!announce) return null;
      return switch (_status!) {
        RapidModelStatus.current => l.ocrSettingsCurrent,
        RapidModelStatus.updateAvailable => l.ocrSettingsAvailable,
        RapidModelStatus.missing => l.ocrSettingsNotInstalled,
      };
    });
  }

  Future<void> _install() {
    final l = L10n.of(context);
    return _run(l.pdfOcrInstallError, () async {
      await _local.install(onProgress: (progress) {
        if (mounted) setState(() => _progress = progress);
      });
      _status = RapidModelStatus.current;
      return l.ocrSettingsCurrent;
    });
  }

  Future<void> _delete() async {
    final l = L10n.of(context);
    if (!await _confirm(
            context, l.ocrSettingsDelete, l.ocrSettingsDeleteHint) ||
        !mounted) {
      return;
    }
    await _run(l.ocrSettingsModelError, () async {
      await _local.deleteModels();
      _status = RapidModelStatus.missing;
      return null;
    });
  }

  Future<void> _connect() async {
    final l = L10n.of(context);
    final cloudUrl = MineruOcr.cloudUrl;
    final url = cloudUrl ?? _url.text.trim();
    final token = cloudUrl == null ? _token.text.trim() : '';
    if (cloudUrl != null
        ? !MineruOcr.cloudReady
        : !MineruOcr.validConfig(url: url, token: token)) {
      setState(() => _message =
          cloudUrl == null ? l.pdfOcrConfigError : l.cloudServicesFailed);
      return;
    }
    final cloud =
        cloudUrl == null ? null : CloudServiceProfile.client('mineru');
    final target = cloud == null ? url : '${l.cloudServicesTitle} · $url';
    if (!await _confirm(
            context, l.ocrSettingsTest, '$target\n\n${l.ocrSettingsTestHint}',
            accept: l.pdfOcrAgree) ||
        !mounted) {
      return;
    }
    await _run(l.ocrSettingsFailed, () async {
      if (cloud?.scope != CloudServiceProfile.scope('mineru')) {
        return l.cloudServicesChanged;
      }
      final test = _test = cloud == null
          ? MineruOcr(url: url, token: token)
          : MineruOcr.cloud(cloud, url);
      try {
        return await test.testConnection()
            ? l.ocrSettingsSuccess
            : l.ocrSettingsFailed;
      } finally {
        test.dispose();
        _test = null;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final config = _saved;
    final cloudUrl = MineruOcr.cloudUrl;
    if (_loadError) {
      return Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(l.ocrSettingsLoadError),
        TextButton(onPressed: _load, child: Text(l.commonRetry)),
      ]));
    }
    if (config == null) return const Center(child: CircularProgressIndicator());
    final muted = Theme.of(context).textTheme.bodySmall;
    return settingsSections(sections: [
      SettingsSection(
          title:
              Text(widget.remoteOnly ? l.pdfOcrRemote : l.ocrSettingsDefault),
          tiles: [
            CustomSettingsTile(
                child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!widget.remoteOnly)
                      Wrap(spacing: 8, runSpacing: 4, children: [
                        for (final engine in OcrEngine.values)
                          ChoiceChip(
                            label: Text(switch (engine) {
                              OcrEngine.local => l.pdfOcrLocal,
                              OcrEngine.mineru => l.pdfOcrRemote,
                              OcrEngine.vision => l.pdfOcrAi,
                            }),
                            selected: engine == config.engine,
                            onSelected: _busy
                                ? null
                                : (_) {
                                    if (engine != config.engine) {
                                      _save(engine: engine);
                                    }
                                  },
                          ),
                      ]),
                    const SizedBox(height: 12),
                    if (config.engine == OcrEngine.mineru ||
                        widget.remoteOnly) ...[
                      Text(l.ocrSettingsRemoteInfo),
                      if (cloudUrl != null) ...[
                        const SizedBox(height: 8),
                        Text(l.cloudServicesManaged),
                        Text(cloudUrl),
                        if (!MineruOcr.cloudReady)
                          Text(MineruOcr.cloudChanged
                              ? l.cloudServicesChanged
                              : l.cloudServicesFailed),
                      ] else ...[
                        TextField(
                          controller: _url,
                          enabled: !_busy,
                          keyboardType: TextInputType.url,
                          autocorrect: false,
                          onChanged: (_) {
                            _token.clear();
                            setState(() => _message = null);
                          },
                          decoration: InputDecoration(labelText: l.pdfOcrUrl),
                        ),
                        TextField(
                          controller: _token,
                          enabled: !_busy,
                          obscureText: true,
                          enableSuggestions: false,
                          autocorrect: false,
                          onChanged: (_) => setState(() => _message = null),
                          decoration:
                              InputDecoration(labelText: l.ocrSettingsApiKey),
                        ),
                        const SizedBox(height: 8),
                        Text(l.pdfOcrConfigInfo, style: muted),
                      ],
                      const SizedBox(height: 8),
                      Text(l.ocrSettingsTestHint, style: muted),
                      Wrap(spacing: 8, children: [
                        if (cloudUrl == null)
                          FilledButton(
                              onPressed: _busy ? null : () => _save(),
                              child: Text(l.commonSave)),
                        OutlinedButton(
                            onPressed: _busy ||
                                    cloudUrl != null && !MineruOcr.cloudReady
                                ? null
                                : _connect,
                            child: Text(l.ocrSettingsTest)),
                      ]),
                    ] else if (config.engine == OcrEngine.vision) ...[
                      const OcrModelTile(),
                      Text(l.ocrSettingsRemoteInfo, style: muted),
                    ] else ...[
                      Text(
                          '${l.ocrSettingsModel} · ${RapidOcr.version} · 15 MB',
                          style: Theme.of(context).textTheme.titleSmall),
                      if (_status != null)
                        Text(switch (_status!) {
                          RapidModelStatus.current => l.ocrSettingsInstalled,
                          RapidModelStatus.updateAvailable =>
                            l.ocrSettingsAvailable,
                          RapidModelStatus.missing => l.ocrSettingsNotInstalled,
                        }),
                      const SizedBox(height: 6),
                      Text(l.pdfOcrLocalInfo, style: muted),
                      Wrap(spacing: 8, children: [
                        if (_status != RapidModelStatus.current)
                          FilledButton(
                            onPressed: _busy ? null : _install,
                            child: Text(
                                _status == RapidModelStatus.updateAvailable
                                    ? l.commonUpdate
                                    : l.commonDownload),
                          ),
                        OutlinedButton(
                            onPressed: _busy
                                ? null
                                : () => _checkModel(announce: true),
                            child: Text(l.ocrSettingsCheck)),
                        if (_status != null &&
                            _status != RapidModelStatus.missing)
                          TextButton(
                              onPressed: _busy ? null : _delete,
                              child: Text(l.commonDelete)),
                      ]),
                    ],
                    if (_busy) LinearProgressIndicator(value: _progress),
                    if (_message != null)
                      Semantics(liveRegion: true, child: Text(_message!)),
                  ]),
            )),
          ]),
      if (!widget.remoteOnly)
        SettingsSection(title: Text(l.ocrSettingsData), tiles: [
          SettingsTile.navigation(
            leading: const Icon(Icons.storage_outlined),
            title: Text(l.ocrSettingsCache),
            description: Text(l.ocrSettingsCacheHint),
            onPressed: (context) => Navigator.push(context,
                MaterialPageRoute<void>(builder: (_) => const _CachePage())),
          ),
        ]),
    ]);
  }
}

Future<bool> _confirm(BuildContext context, String title, String info,
    {String? accept}) async {
  final l = L10n.of(context);
  return await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: Text(title),
          content: Text(info),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(l.commonCancel)),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(accept ?? l.commonDelete)),
          ],
        ),
      ) ??
      false;
}

class _CachePage extends StatefulWidget {
  const _CachePage();
  @override
  State<_CachePage> createState() => _CachePageState();
}

class _CachePageState extends State<_CachePage> {
  late Future<List<OcrCacheEntry>> _entries = _load();

  Future<List<OcrCacheEntry>> _load() async {
    final books = await bookDao.selectBooks();
    return OcrStore.caches(titlesByHash: {
      for (final b in books)
        if (b.md5?.isNotEmpty == true) b.md5!: b.title,
    });
  }

  Future<void> _clear(OcrCacheEntry entry, String title) async {
    final l = L10n.of(context);
    if (!await _confirm(context, l.pdfOcrClear, '$title\n\n${l.pdfOcrKeep}') ||
        !mounted) {
      return;
    }
    try {
      await entry.clear();
      if (mounted) setState(() => _entries = _load());
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(l.ocrSettingsClearError)));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l.ocrSettingsCache)),
      body: FutureBuilder<List<OcrCacheEntry>>(
        future: _entries,
        builder: (_, snapshot) {
          if (snapshot.hasError) {
            return Center(
                child: TextButton(
              onPressed: () => setState(() => _entries = _load()),
              child: Text('${l.ocrSettingsLoadError}  ${l.commonRetry}'),
            ));
          }
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          final entries = snapshot.requireData;
          if (entries.isEmpty) return Center(child: Text(l.ocrSettingsEmpty));
          return ListView.builder(
            itemCount: entries.length,
            itemBuilder: (_, i) {
              final entry = entries[i];
              final name = entry.title ??
                  '${l.ocrSettingsUnknown} · ${entry.id.substring(0, 8)}';
              final size = entry.bytes < 1024 * 1024
                  ? '${(entry.bytes / 1024).ceil()} KB'
                  : '${(entry.bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
              return ListTile(
                title: Text(name),
                subtitle: Text('${l.pdfOcrTotal}  ${entry.pages} · $size'),
                trailing: IconButton(
                  tooltip: l.pdfOcrClear,
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () => _clear(entry, name),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

class OcrModelTile extends StatefulWidget {
  const OcrModelTile({super.key});

  @override
  State<OcrModelTile> createState() => _OcrModelTileState();
}

class _OcrModelTileState extends State<OcrModelTile> {
  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final provider = VisionOcr.configured();
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(l.settingsAiProviderModel),
      subtitle: Text(provider != null
          ? VisionOcr.destination(provider)
          : isAiScenarioEnabled(AiScenario.ocr)
              ? getAiRoute(AiScenario.ocr) != null ||
                      loadAiProviders().isNotEmpty
                  ? aiScenarioIssue(l, loadAiProviders(), AiScenario.ocr) ??
                      l.pdfOcrAiMissing
                  : l.pdfOcrAiMissing
              : l.aiSceneOff),
      trailing: const Icon(Icons.chevron_right),
      onTap: () async {
        await showAiScenarioSettings(context, AiScenario.ocr);
        if (mounted) setState(() {});
      },
    );
  }
}
