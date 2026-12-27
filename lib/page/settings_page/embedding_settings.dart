import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'dart:async';
import 'dart:io';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/book_indexes.dart';
import 'package:anx_reader/page/settings_page/cloud_indexes.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

export 'package:anx_reader/service/book_index/local_model_settings.dart'
    show selectedLocalModel;

const _wifiKey = 'embeddingWifiOnly';

class EmbeddingSettingsPage extends StatefulWidget {
  const EmbeddingSettingsPage({
    super.key,
    this.embedded = false,
    this.installer,
  });

  final bool embedded;
  final ModelInstall? installer;

  @override
  State<EmbeddingSettingsPage> createState() => _EmbeddingSettingsPageState();
}

class _EmbeddingSettingsPageState extends State<EmbeddingSettingsPage> {
  ModelInstall get _installer => widget.installer ?? ModelInstall.instance;
  SharedPreferences? _prefs;
  Set<LocalModel> _installed = {};
  Map<LocalModel, int> _partial = {};
  LocalModel? _busy;
  CancelToken? _download;
  ({LocalModel model, String text, bool error})? _notice;
  bool _receiving = false;
  bool _loadFailed = false;

  LocalModel? get _preferred =>
      preferredModels(_prefs!).where(_installed.contains).firstOrNull;
  bool get _hybrid =>
      _installed.isNotEmpty && _prefs!.getBool(localSemanticKey) != false;
  bool get _wifiOnly => _prefs!.getBool(_wifiKey) ?? true;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _download?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      final prefs =
          LibraryWorkspace.open(await SharedPreferences.getInstance());
      final installed = <LocalModel>{};
      final partial = <LocalModel, int>{};
      for (final m in LocalModel.values) {
        if (await _installer.installed(m)) {
          installed.add(m);
        } else {
          partial[m] = await _installer.downloadedBytes(m);
        }
      }
      if (!mounted) return;
      setState(() {
        _prefs = prefs;
        _installed = installed;
        _partial = partial;
        _loadFailed = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadFailed = true);
    }
  }

  Future<void> _run(
    LocalModel model,
    Future<bool> Function() task, {
    bool removing = false,
    CancelToken? cancel,
  }) async {
    final l10n = L10n.of(context);
    setState(() {
      _busy = model;
      _download = cancel;
      _receiving = false;
      _notice = null;
    });
    String? message;
    bool completed = false;
    try {
      completed = await task();
    } on FormatException {
      message = l10n.embeddingInvalidFiles;
    } catch (error) {
      if (cancel?.isCancelled == true) {
        if (cancel!.cancelError?.error == 'wifi') {
          message = l10n.embeddingWifiPaused;
        }
      } else {
        message = switch (error) {
          FileSystemException() ||
          DioException(error: FileSystemException()) =>
            l10n.embeddingStorageError,
          TimeoutException() => l10n.embeddingTimeout,
          DioException(
            type: DioExceptionType.connectionTimeout ||
                DioExceptionType.receiveTimeout
          ) =>
            l10n.embeddingTimeout,
          TlsException() ||
          DioException(type: DioExceptionType.badCertificate) ||
          DioException(error: TlsException()) =>
            l10n.embeddingCertificate,
          DioException(response: Response(statusCode: final int code)) =>
            l10n.embeddingServerError(code),
          DioException() ||
          SocketException() ||
          HttpException() =>
            l10n.embeddingNetwork,
          _ => cancel == null
              ? l10n.embeddingStorageError
              : l10n.embeddingDownloadFailed,
        };
      }
    } finally {
      if (mounted) await _refresh();
      if (mounted) {
        setState(() {
          _busy = null;
          _download = null;
          if (message != null || completed) {
            _notice = (
              model: model,
              text: message ??
                  (removing ? l10n.embeddingRemoved : l10n.embeddingInstalled),
              error: message != null,
            );
          }
        });
      }
    }
  }

  Future<void> _startDownload(LocalModel m) {
    final token = CancelToken();
    return _run(m, () async {
      await _installer.download(
        m,
        cancel: token,
        wifiOnly: _wifiOnly,
        progress: (bytes) {
          if (!mounted || token.isCancelled) return;
          if (!_receiving ||
              bytes == m.bytes ||
              (bytes - (_partial[m] ?? 0)).abs() >= 65536) {
            setState(() {
              _receiving = true;
              _partial[m] = bytes;
            });
          }
        },
      );
      if (_installed.isEmpty) await _prefs!.setString(localModelKey, m.key);
      return true;
    }, cancel: token);
  }

  Future<void> _import(LocalModel m) async {
    final l10n = L10n.of(context);
    final copied = <String>{};
    final pick = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(builder: (context, update) {
        Widget copy(String label, String url) => TextButton.icon(
              icon: Icon(copied.contains(url) ? Icons.check : Icons.copy),
              label: Text(label),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: url));
                if (context.mounted) update(() => copied.add(url));
              },
            );
        return AlertDialog(
          scrollable: true,
          title: Text(m.title),
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.embeddingImportHint),
              copy(l10n.embeddingCopyModel, m.modelUrl),
              copy(l10n.embeddingCopyTokenizer, m.tokenizerUrl),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l10n.commonCancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.embeddingPickFiles),
            ),
          ],
        );
      }),
    );
    if (!mounted || pick != true) return;
    await _run(m, () async {
      // Android document providers may not recognize the ONNX MIME type.
      final result = await FilePicker.platform.pickFiles(allowMultiple: true);
      if (result == null || !mounted) return false;
      final files = result.paths.whereType<String>().map(File.new).toList();
      if (files.length != 2 || result.count != 2) throw const FormatException();
      await _installer.importFiles(m, files);
      if (_installed.isEmpty) await _prefs!.setString(localModelKey, m.key);
      return true;
    });
  }

  Future<void> _remove(LocalModel m) async {
    final l10n = L10n.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(m.title),
        content: Text(l10n.embeddingRemove),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.commonCancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.commonDelete),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) {
      await _run(m, () async {
        await _installer.remove(m);
        if (_preferred == m) {
          final next = _installed.where((other) => other != m).firstOrNull;
          if (next == null) {
            await _prefs!.remove(localModelKey);
          } else {
            await _prefs!.setString(localModelKey, next.key);
          }
        }
        return true;
      }, removing: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final Widget body;
    if (_loadFailed) {
      body = Center(
        child: TextButton.icon(
          onPressed: _refresh,
          icon: const Icon(Icons.refresh),
          label: Text(l10n.embeddingStorageError),
        ),
      );
    } else if (_prefs == null) {
      body = const Center(child: CircularProgressIndicator());
    } else {
      final theme = Theme.of(context);
      final list = ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(l10n.embeddingMode, style: theme.textTheme.titleMedium),
          const SizedBox(height: 12),
          SegmentedButton<bool>(
            segments: [
              ButtonSegment(value: false, label: Text(l10n.embeddingKeywords)),
              ButtonSegment(
                value: true,
                label: Text(l10n.embeddingHybrid),
                enabled: _installed.isNotEmpty,
              ),
            ],
            selected: {_hybrid},
            onSelectionChanged: (value) async {
              await _prefs!.setBool(localSemanticKey, value.single);
              if (mounted) setState(() {});
            },
          ),
          const SizedBox(height: 12),
          if (_installed.isEmpty && _prefs!.getBool(localSemanticKey) != false)
            Text(l10n.embeddingFirstInstall),
          Text(l10n.embeddingPrivacy, style: theme.textTheme.bodyMedium),
          if (_hybrid)
            Text(l10n.lookupHybridHint, style: theme.textTheme.bodyMedium),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.library_books_outlined),
            title: Text(l10n.manageBookIndexes),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) =>
                    BookIndexesPage(model: _hybrid ? _preferred : null))),
          ),
          const SizedBox(height: 24),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.cloud_sync_outlined),
            title: Text(l10n.vectorCloud),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => const CloudIndexesPage())),
          ),
          if (_hybrid) ...[
            Text(l10n.embeddingBatchSize, style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            SegmentedButton<int>(
              segments: [
                for (final size in localBatchSizes)
                  ButtonSegment(value: size, label: Text('$size')),
              ],
              selected: {localBatchSize(_prefs!)},
              onSelectionChanged: (value) async {
                await _prefs!.setInt(localBatchKey, value.single);
                if (mounted) setState(() {});
              },
            ),
            const SizedBox(height: 8),
            Text(l10n.embeddingBatchHint, style: theme.textTheme.bodyMedium),
            const SizedBox(height: 24),
          ],
          Text(l10n.embeddingModels, style: theme.textTheme.titleMedium),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(l10n.embeddingWifiOnly),
            value: _wifiOnly,
            onChanged: _download != null
                ? null
                : (value) async {
                    await _prefs!.setBool(_wifiKey, value);
                    if (mounted) setState(() {});
                  },
          ),
          for (final m in LocalModel.values) ...[
            const Divider(height: 24),
            _modelRow(m, l10n),
          ],
        ],
      );
      // Keep feedback in this pane even if a model row has scrolled away.
      body = Column(children: [
        Expanded(child: list),
        if (_notice case final notice?)
          Semantics(
            liveRegion: true,
            child: Material(
              color: notice.error
                  ? theme.colorScheme.errorContainer
                  : theme.colorScheme.secondaryContainer,
              child: ListTile(
                title: Text(notice.model.title),
                subtitle: Text(notice.text),
                trailing: IconButton(
                  tooltip: MaterialLocalizations.of(context).closeButtonLabel,
                  onPressed: () => setState(() => _notice = null),
                  icon: const Icon(Icons.close),
                ),
              ),
            ),
          ),
      ]);
    }
    if (widget.embedded) {
      return Material(type: MaterialType.transparency, child: body);
    }
    return Scaffold(
      appBar: AppBar(title: Text(l10n.embeddingSettingsTitle)),
      body: SafeArea(child: body),
    );
  }

  Widget _modelRow(LocalModel m, L10n l10n) {
    final installed = _installed.contains(m);
    final active = _hybrid && _preferred == m;
    final progress = _partial[m] ?? 0;
    final downloading = _busy == m && _download != null;
    final connecting = downloading && !_receiving;
    final language = m == LocalModel.bge
        ? l10n.embeddingChinese
        : l10n.embeddingMultilingual;
    String size(int bytes) => bytes < 1024
        ? '$bytes B'
        : bytes < 1048576
            ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
            : '${(bytes / 1048576).toStringAsFixed(1)} MiB';
    final percent = progress * 100 ~/ m.bytes;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(m.title, style: Theme.of(context).textTheme.titleMedium),
        Text('$language · ${size(m.bytes)}'),
        if (_busy == m || progress > 0) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: _busy == m &&
                    (!downloading || connecting || progress == m.bytes)
                ? null
                : progress / m.bytes,
          ),
          if (connecting)
            Text(l10n.embeddingConnecting)
          else if (downloading && progress == m.bytes)
            Text(l10n.embeddingVerifying)
          else if (progress > 0)
            Text('${size(progress)} · ${percent == 0 ? '<1' : percent}%'),
        ],
        Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (downloading)
              TextButton.icon(
                onPressed: () => _download?.cancel(),
                icon: const Icon(Icons.pause),
                label: Text(l10n.commonPause),
              )
            else if (installed)
              TextButton.icon(
                onPressed: active || _busy != null
                    ? null
                    : () async {
                        await _prefs!.setString(localModelKey, m.key);
                        await _prefs!.setBool(localSemanticKey, true);
                        if (mounted) setState(() {});
                      },
                icon: Icon(
                    active ? Icons.check_circle : Icons.radio_button_unchecked),
                label: Text(active ? l10n.embeddingUsing : l10n.embeddingUse),
              )
            else ...[
              TextButton.icon(
                onPressed: _busy == null ? () => _startDownload(m) : null,
                icon: Icon(progress > 0 ? Icons.play_arrow : Icons.download),
                label: Text(
                    progress > 0 ? l10n.commonResume : l10n.commonDownload),
              ),
              TextButton.icon(
                onPressed: _busy == null ? () => _import(m) : null,
                icon: const Icon(Icons.file_open_outlined),
                label: Text(l10n.embeddingImport),
              ),
            ],
            if (!downloading && (installed || progress > 0))
              IconButton(
                onPressed: _busy == null ? () => _remove(m) : null,
                tooltip: l10n.commonDelete,
                icon: const Icon(Icons.delete_outline),
              ),
          ],
        ),
      ],
    );
  }
}
