import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/vector_jobs.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:flutter/material.dart';
import 'embedding_settings.dart';

Future<bool> confirmIndexAction(
    BuildContext context, String title, String message,
    {bool destructive = false}) async {
  final l = L10n.of(context);
  return await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
                  scrollable: true,
                  title: Text(title),
                  content: Text(message),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: Text(l.commonCancel)),
                    FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        style: destructive
                            ? FilledButton.styleFrom(
                                backgroundColor:
                                    Theme.of(ctx).colorScheme.error)
                            : null,
                        child: Text(
                            destructive ? l.commonDelete : l.commonConfirm)),
                  ])) ??
      false;
}

class IndexTaskCard extends StatelessWidget {
  const IndexTaskCard({super.key, this.inSyncCenter = false});
  final bool inSyncCenter;
  @override
  Widget build(BuildContext context) {
    final jobs = VectorJobs.instance;
    final l = L10n.of(context);
    return ListenableBuilder(
        listenable: jobs,
        builder: (ctx, _) {
          final s = jobs.stats;
          if (jobs.action == null ||
              (inSyncCenter &&
                  jobs.action == VectorAction.sync &&
                  !jobs.running &&
                  !jobs.canRetry)) {
            return const SizedBox.shrink();
          }
          final summary = switch (jobs.action) {
            VectorAction.build => l.vectorBuilt(s.built, s.failed, s.skipped),
            VectorAction.remove =>
              l.vectorRemoved(s.removed, indexSize(s.bytes)),
            _ => vectorSummary(l, s),
          };
          return Card.filled(
              child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 8, 4),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (inSyncCenter)
                          Text(jobs.action == VectorAction.build
                              ? l.vectorBatch
                              : l.vectorCloud),
                        if (jobs.running) ...[
                          Text(
                              '${jobs.done}/${jobs.total} · ${jobs.active ?? ""}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                          LinearProgressIndicator(
                              value: jobs.total == 0
                                  ? null
                                  : jobs.done / jobs.total),
                        ],
                        Text(summary, style: Theme.of(ctx).textTheme.bodySmall),
                        if (jobs.action == VectorAction.remove ||
                            jobs.action == VectorAction.build) ...[
                          if (jobs.paused) Text(l.vectorPaused),
                          if (jobs.blocked) Text(l.vectorWaiting),
                        ],
                        if (s.failed > 0)
                          Text(
                              [l.vectorUnavailable, ...jobs.problems.take(3)]
                                  .join('\n'),
                              maxLines: 5,
                              overflow: TextOverflow.ellipsis),
                        Wrap(alignment: WrapAlignment.end, children: [
                          if (jobs.running)
                            TextButton(
                                onPressed: jobs.pausing ? null : jobs.pause,
                                child: Text(l.vectorPause))
                          else ...[
                            if (jobs.canRetry)
                              TextButton(
                                  onPressed: jobs.resume,
                                  child: Text(jobs.paused
                                      ? l.vectorContinue
                                      : l.commonRetry)),
                            IconButton(
                                tooltip: MaterialLocalizations.of(ctx)
                                    .closeButtonTooltip,
                                onPressed: jobs.dismiss,
                                icon: const Icon(Icons.close, size: 18)),
                          ],
                        ])
                      ])));
        });
  }
}

class CloudIndexesPage extends StatefulWidget {
  const CloudIndexesPage({super.key, this.storage});
  final VectorCloud? storage;
  @override
  State<CloudIndexesPage> createState() => _CloudIndexesPageState();
}

class _CloudIndexesPageState extends State<CloudIndexesPage> {
  final jobs = VectorJobs.instance;
  VectorCloud? cloud;
  LocalModel? model;
  bool busy = false;
  bool failed = false;
  bool blocked = false;
  int revision = 0;
  List<Book> books = [];
  Map<String, Book> known = {};
  Set<String> ready = {};
  Set<String> available = {};
  Set<String> removed = {};

  @override
  void initState() {
    super.initState();
    jobs.addListener(_changed);
    _load();
  }

  @override
  void dispose() {
    jobs.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!jobs.running && jobs.action != null) {
      _load();
    } else {
      setState(() {});
    }
  }

  Future<void> _load() async {
    final request = ++revision;
    setState(() {
      busy = VectorSettings.enabled;
      failed = blocked = false;
      cloud = null;
    });
    if (!busy) return;
    try {
      final server = widget.storage ?? VectorCloud(VectorSettings.client());
      await server.refresh();
      LocalModel? local;
      try {
        local = await selectedLocalModel();
      } catch (_) {
        // A missing model must not prevent inspection or cleanup.
      }
      final all = await bookDao.selectBooks();
      final cache = await BookIndex.instance.inventory();
      final names = <String, Book>{};
      final existing = <String>{};
      final archived = <String>{};
      final canUse = <String>{};
      final complete = <String>{};
      for (final b in all) {
        final info = cache[b.id];
        final hash = info?.fingerprint ?? b.md5?.toLowerCase();
        if (hash == null) continue;
        if (b.isDeleted) {
          archived.add(hash);
          names.putIfAbsent(hash, () => b);
          continue;
        }
        existing.add(hash);
        names[hash] = b;
        if (local == null || !BookIndex.supports(b)) continue;
        final id = '${hash}_${local.key}';
        if (!server.files.containsKey(id) || server.deleted.contains(id))
          continue;
        if (!await File(b.fileFullPath).exists()) continue;
        if (info != null && info.models[local.key] == info.total) {
          complete.add(id);
        } else {
          canUse.add(id);
        }
      }
      if (!mounted || request != revision || !VectorSettings.enabled) return;
      cloud = server;
      model = local;
      known = names;
      ready = complete;
      available = canUse.difference(complete);
      removed = archived.difference(existing);
      books = all.where((b) => !b.isDeleted && BookIndex.supports(b)).toList();
    } on VectorNetworkBlocked {
      if (request == revision) blocked = true;
    } catch (_) {
      if (request == revision) failed = true;
    } finally {
      if (mounted && request == revision) setState(() => busy = false);
    }
  }

  Future<void> _clear(List<CloudIndex> items, String label) async {
    final server = cloud;
    if (server == null || items.isEmpty) return;
    final bytes = items.fold(0, (n, i) => n + i.bytes);
    final l = L10n.of(context);
    if (!await confirmIndexAction(
        context, label, l.vectorConfirm(items.length, indexSize(bytes)),
        destructive: true)) return;
    if (!mounted || jobs.running || !VectorSettings.enabled || server != cloud)
      return;
    await jobs.run(VectorAction.remove,
        model: null, books: const [], cloud: server, removing: items);
  }

  Future<void> _transfer(VectorAction mode, [Book? book]) async {
    final server = cloud;
    if (model == null || server == null) return;
    final l = L10n.of(context);
    if (mode == VectorAction.upload &&
        !await confirmIndexAction(context, l.vectorUploadAll,
            '${model!.title}\n${l.vectorMatch}\n${l.vectorPrivacy}')) return;
    if (!mounted || jobs.running || server != cloud) return;
    await jobs.run(mode,
        model: model, cloud: server, books: book == null ? books : [book]);
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final enabled = VectorSettings.enabled;
    final lock = jobs.running || busy;
    final server = cloud;
    final files = server?.files.values.toList() ?? [];
    final bytes = files.fold(0, (n, f) => n + f.bytes);
    final trash = files.where((i) => removed.contains(i.fingerprint)).toList();
    final groups = <String, List<CloudIndex>>{};
    for (final f in files) {
      groups.putIfAbsent(f.modelKey, () => []).add(f);
    }
    Widget toggle(String key, String label, bool value, [String? hint]) =>
        SwitchListTile.adaptive(
            value: value,
            title: Text(label),
            subtitle: hint == null ? null : Text(hint),
            onChanged: jobs.running
                ? null
                : (v) async {
                    await VectorSettings.setFlag(key, v);
                    if (mounted) await _load();
                  });
    return Scaffold(
        appBar: AppBar(title: Text(l.vectorCloud), actions: [
          if (enabled)
            IconButton(
                icon: const Icon(Icons.refresh),
                tooltip: l.commonRefresh,
                onPressed: lock ? null : _load),
        ]),
        body: SafeArea(
            child: ListView(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
                children: [
              SwitchListTile.adaptive(
                  value: enabled,
                  title: Text(l.vectorEnable),
                  subtitle: Text(VectorSettings.configured
                      ? l.vectorPrivacy
                      : l.vectorNeedSync),
                  onChanged: jobs.running || !VectorSettings.configured
                      ? null
                      : (v) async {
                          await VectorSettings.enable(v);
                          if (mounted) await _load();
                        }),
              if (enabled) ...[
                toggle('wifi', l.vectorWifi, VectorSettings.wifi,
                    Prefs().onlySyncWhenWifi ? l.webdavOnlyWifi : null),
                toggle('download', l.vectorReceive, VectorSettings.download),
                toggle('upload', l.vectorSend, VectorSettings.upload,
                    l.vectorSendHint),
                const Divider(),
                const IndexTaskCard(),
                if (busy) const LinearProgressIndicator(),
                if (failed || blocked)
                  ListTile(
                      title:
                          Text(blocked ? l.vectorWaiting : l.vectorUnavailable),
                      trailing: TextButton(
                          onPressed: _load, child: Text(l.commonRetry))),
                if (server != null) ...[
                  ListTile(
                      title: Text(l.vectorUsage(
                          available.length, files.length, indexSize(bytes))),
                      subtitle: Text(model == null
                          ? l.vectorOnlyText
                          : '${model!.title}\n${l.vectorMatch}')),
                  if (model != null)
                    Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        children: [
                          OutlinedButton.icon(
                              icon: const Icon(Icons.cloud_upload_outlined),
                              label: Text(l.vectorUploadAll),
                              onPressed: lock || books.isEmpty
                                  ? null
                                  : () => _transfer(VectorAction.upload)),
                          FilledButton.tonalIcon(
                              icon: const Icon(Icons.cloud_download_outlined),
                              label: Text(l.vectorDownloadAll),
                              onPressed: lock || available.isEmpty
                                  ? null
                                  : () => _transfer(VectorAction.download)),
                        ]),
                  for (final group in groups.values)
                    ExpansionTile(
                        title: Text(group.first.modelName),
                        subtitle: Text(
                            '${group.length} · ${indexSize(group.fold<int>(0, (n, e) => n + e.bytes))}'),
                        children: [
                          for (final i in group)
                            ListTile(
                                title: Text(known[i.fingerprint]?.title ??
                                    l.vectorUnknown(
                                        i.fingerprint.substring(0, 8))),
                                subtitle: Text([
                                  indexSize(i.bytes),
                                  if (server.deleted.contains(i.id))
                                    l.vectorPendingRemoval
                                  else if (available.contains(i.id))
                                    l.vectorReuse
                                  else if (ready.contains(i.id))
                                    l.vectorPresent
                                ].join(' · ')),
                                onTap: lock || !available.contains(i.id)
                                    ? null
                                    : () => _transfer(VectorAction.download,
                                        known[i.fingerprint]),
                                trailing: IconButton(
                                    icon: const Icon(Icons.delete_outline),
                                    tooltip: l.vectorClear,
                                    onPressed: lock
                                        ? null
                                        : () => _clear(
                                            [i],
                                            known[i.fingerprint]?.title ??
                                                l.vectorClear))),
                          TextButton(
                              onPressed: lock
                                  ? null
                                  : () => _clear(group, group.first.modelName),
                              child: Text(l.vectorClearModel)),
                        ]),
                  if (trash.isNotEmpty)
                    ListTile(
                        title: Text(l.vectorCleanup),
                        leading: const Icon(Icons.cleaning_services_outlined),
                        onTap:
                            lock ? null : () => _clear(trash, l.vectorCleanup)),
                  if (files.isNotEmpty)
                    ListTile(
                        title: Text(l.vectorClearAll,
                            style: TextStyle(
                                color: Theme.of(context).colorScheme.error)),
                        leading: const Icon(Icons.delete_sweep_outlined),
                        onTap: lock
                            ? null
                            : () => _clear(files, l.vectorClearAll)),
                ]
              ]
            ])));
  }
}
