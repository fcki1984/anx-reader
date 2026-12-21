import 'dart:io';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/page/settings_page/cloud_indexes.dart';
import 'package:anx_reader/service/book_index/vector_jobs.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:flutter/material.dart';

enum _Action { build, redo, clear, upload, download }

class BookIndexesPage extends StatefulWidget {
  const BookIndexesPage({super.key, required this.model});
  final LocalModel? model;

  @override
  State<BookIndexesPage> createState() => _BookIndexesPageState();
}

class _BookIndexesPageState extends State<BookIndexesPage> {
  final _index = BookIndex.instance;
  final _job = LocalIndex.instance;
  final _batch = VectorJobs.instance;
  final _selected = <int>{};
  bool _selecting = false;
  bool get _cloud => widget.model != null && VectorSettings.enabled;
  bool get _busy => _working != null || _job.busy || _batch.running;
  List<Book>? _books;
  Map<int, BookIndexInfo> _cache = {};
  final _errors = <int, String>{};
  bool _unavailable = false;
  bool _onlyCached = false;
  String _query = '';
  int? _working;
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    _job.addListener(_jobChanged);
    _batch.addListener(_jobChanged);
    _load();
  }

  @override
  void dispose() {
    _job.removeListener(_jobChanged);
    _batch.removeListener(_jobChanged);
    super.dispose();
  }

  void _jobChanged() {
    if (!_busy) {
      setState(() {});
      _load();
    } else {
      setState(() {});
    }
  }

  Future<void> _load() async {
    final revision = ++_revision;
    try {
      final books = await bookDao.selectNotDeleteBooks();
      final data = await _index.inventory();
      if (!mounted || revision != _revision) return;
      setState(() {
        _books = books.where(BookIndex.supports).toList();
        _cache = data;
        _unavailable = false;
      });
    } catch (_) {
      if (mounted && revision == _revision) setState(() => _unavailable = true);
    }
  }

  Future<void> _run(Book book, _Action action) async {
    if (_busy) return;
    if (action == _Action.upload || action == _Action.download) {
      if (_cloud) {
        await transferBookIndex(context, book, widget.model!,
            upload: action == _Action.upload);
      }
      return;
    }
    final l = L10n.of(context);
    final clear = action == _Action.clear;
    if (action != _Action.build) {
      final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
                scrollable: true,
                title: Text(book.title),
                content: Text(clear ? l.indexClearHint : l.bookVectorCheck),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(l.commonCancel)),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(clear ? l.indexClear : l.bookVectorRedo)),
                ],
              ));
      if (!mounted || confirmed != true || _working != null || _job.busy)
        return;
    }
    setState(() {
      _working = book.id;
      _errors.remove(book.id);
    });
    try {
      if (clear) {
        await _index.remove(book.id, reportFailure: true);
      } else {
        if (!await File(book.fileFullPath).exists()) {
          _errors[book.id] = l.indexMissingFile;
          return;
        }
        if (action == _Action.redo) {
          await _index.rebuild(book);
        } else {
          await _index.ensure(book);
        }
        if (widget.model case final model?) {
          if (!await _job.start(book, model) && !_job.paused) {
            _errors[book.id] = _job.busy ? l.bookVectorBusy : l.bookVectorError;
          }
        }
      }
    } on NoBookText {
      _errors[book.id] = l.bookNoText;
    } catch (_) {
      _errors[book.id] = clear ? l.indexUnavailable : l.bookIndexError;
    } finally {
      if (mounted) {
        await _load();
        if (mounted) setState(() => _working = null);
      }
    }
  }

  Future<void> _start(List<Book> books, _Action action) async {
    if (_busy || books.isEmpty) return;
    final l = L10n.of(context);
    final model = widget.model;
    final cloud = action == _Action.build || !_cloud
        ? null
        : VectorCloud(VectorSettings.client());
    if (action != _Action.download) {
      final title = action == _Action.build ? l.vectorBatch : l.vectorUpload;
      final hint =
          action == _Action.build ? l.vectorBatchHint : l.vectorPrivacy;
      if (!await confirmIndexAction(
          context,
          title,
          [
            l.vectorSelected(books.length),
            if (cloud != null && vectorAccount != null) vectorAccount!,
            model?.title ?? l.vectorOnlyText,
            hint,
            if (action == _Action.build && _cloud && VectorSettings.upload)
              l.vectorSendHint,
          ].join('\n'))) return;
    }
    if (!mounted || _busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _selected.clear();
      _selecting = false;
      _errors.clear();
    });
    if (action == _Action.build) {
      await _batch.build(books, model);
    } else if (_cloud && cloud != null && cloud.currentSession) {
      await _batch.run(
          action == _Action.upload
              ? VectorAction.upload
              : VectorAction.download,
          model: model,
          books: books,
          cloud: cloud);
    }
  }

  void _toggle(int id) {
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  Widget _batchTools(List<Book> shown, L10n l) {
    final chosen = _books!.where((b) => _selected.contains(b.id)).toList();
    final selectedAll =
        shown.isNotEmpty && shown.every((b) => _selected.contains(b.id));
    return Wrap(alignment: WrapAlignment.center, children: [
      TextButton.icon(
          icon: Icon(selectedAll ? Icons.deselect : Icons.select_all),
          label: Text(l.vectorAll),
          onPressed: () => setState(() {
                final ids = shown.map((b) => b.id);
                if (selectedAll) {
                  _selected.removeAll(ids);
                } else {
                  _selected.addAll(ids);
                }
              })),
      FilledButton.tonal(
          onPressed: _busy || chosen.isEmpty
              ? null
              : () => _start(chosen, _Action.build),
          child: Text(l.vectorBatch)),
      if (_cloud) ...[
        TextButton(
            onPressed: _busy || chosen.isEmpty
                ? null
                : () => _start(chosen, _Action.upload),
            child: Text(l.vectorUpload)),
        TextButton(
            onPressed: _busy || chosen.isEmpty
                ? null
                : () => _start(chosen, _Action.download),
            child: Text(l.vectorDownload)),
      ]
    ]);
  }

  Widget _overview(L10n l) {
    final active = _books!.map((b) => _cache[b.id]).whereType<BookIndexInfo>();
    final ready = active
        .where((i) =>
            widget.model == null || i.models[widget.model!.key] == i.total)
        .length;
    final size = active.fold<int>(0, (n, i) => n + i.bytes);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(
            child: Text(l.vectorLocal(ready, indexSize(size), _books!.length))),
        IconButton(
            icon: const Icon(Icons.info_outline, size: 20),
            tooltip: l.indexListHint,
            onPressed: () => showDialog<void>(
                context: context,
                builder: (ctx) => AlertDialog(
                        scrollable: true,
                        title: Text(l.manageBookIndexes),
                        content: Text([
                          l.indexListHint,
                          widget.model?.title ?? l.vectorOnlyText
                        ].join('\n\n')),
                        actions: [
                          TextButton(
                              onPressed: () => Navigator.pop(ctx),
                              child: Text(l.commonOk))
                        ]))),
      ]),
      if (widget.model != null)
        Text(widget.model!.title, style: Theme.of(context).textTheme.bodySmall),
      if (_cloud && vectorAccount != null)
        Text(vectorAccount!, style: Theme.of(context).textTheme.bodySmall),
      if (!_selecting)
        TextButton.icon(
            onPressed: _busy || _books!.isEmpty
                ? null
                : () => setState(() => _selecting = true),
            icon: const Icon(Icons.playlist_add_check),
            label: Text(l.vectorBatch)),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final shown = _books
        ?.where((book) =>
            (!_onlyCached || _cache.containsKey(book.id)) &&
            (_query.isEmpty ||
                book.title.toLowerCase().contains(_query) ||
                book.author.toLowerCase().contains(_query)))
        .toList();
    return Scaffold(
      appBar: AppBar(
          title: Text(
              _selecting
                  ? l.vectorSelected(_selected.length)
                  : l.manageBookIndexes,
              overflow: TextOverflow.ellipsis),
          actions: [
            if (!_selecting)
              IconButton(
                  icon: const Icon(Icons.cloud_sync_outlined),
                  tooltip: l.vectorCloud,
                  onPressed: () async {
                    await Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                            builder: (_) => const CloudIndexesPage()));
                    if (mounted) await _load();
                  }),
            IconButton(
                icon: Icon(_selecting ? Icons.close : Icons.checklist),
                tooltip: _selecting ? l.commonCancel : l.vectorSelect,
                onPressed: () => setState(() {
                      _selecting = !_selecting;
                      _selected.clear();
                    })),
          ]),
      body: SafeArea(
          child: _unavailable
              ? Center(
                  child: TextButton.icon(
                      onPressed: _load,
                      icon: const Icon(Icons.refresh),
                      label: Text(l.indexUnavailable)))
              : shown == null
                  ? const Center(child: CircularProgressIndicator())
                  : Column(children: [
                      Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: TextField(
                            decoration: InputDecoration(
                                hintText: l.indexFindBook,
                                prefixIcon: const Icon(Icons.search)),
                            onChanged: (s) =>
                                setState(() => _query = s.trim().toLowerCase()),
                          )),
                      if (!_selecting)
                        SwitchListTile.adaptive(
                            title: Text(l.indexOnlyCached),
                            value: _onlyCached,
                            onChanged: (v) => setState(() => _onlyCached = v)),
                      Expanded(
                          child: RefreshIndicator(
                              onRefresh: _load,
                              child: ListView.builder(
                                physics: const AlwaysScrollableScrollPhysics(),
                                padding:
                                    const EdgeInsets.fromLTRB(16, 0, 16, 24),
                                itemCount: shown.length + 1,
                                itemBuilder: (context, i) {
                                  if (i == 0)
                                    return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          if (_selecting)
                                            _batchTools(shown, l)
                                          else
                                            _overview(l),
                                          const IndexTaskCard(),
                                          if (shown.isEmpty)
                                            Padding(
                                                padding: const EdgeInsets.only(
                                                    top: 32),
                                                child: Center(
                                                    child: Text(
                                                        l.indexNoMatches))),
                                        ]);
                                  return _row(shown[i - 1], l);
                                },
                              ))),
                    ])),
    );
  }

  Widget _row(Book book, L10n l) {
    final info = _cache[book.id];
    final model = widget.model;
    final running = _job.active(book, model);
    final busy = _busy;
    final outdated = info != null &&
        book.md5?.length == 32 &&
        book.md5!.toLowerCase() != info.fingerprint;
    final total = running ? _job.total : info?.total ?? 0;
    final done = running ? _job.done : info?.models[model?.key] ?? 0;
    final error = _errors[book.id];
    final needsBuild = info == null || (model != null && done < total);
    return Column(
        key: ValueKey(book.id),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Divider(height: 24),
          Row(children: [
            if (_selecting)
              Checkbox(
                  value: _selected.contains(book.id),
                  onChanged: (_) => _toggle(book.id)),
            Expanded(
                child: Text(book.title,
                    style: Theme.of(context).textTheme.titleMedium)),
            if (!_selecting && (info != null || _cloud))
              PopupMenuButton<_Action>(
                  enabled: !busy,
                  onSelected: (action) => _run(book, action),
                  itemBuilder: (_) => [
                        if (_cloud && done == total && total > 0 && !outdated)
                          PopupMenuItem(
                              value: _Action.upload,
                              child: Text(l.vectorUpload)),
                        if (_cloud)
                          PopupMenuItem(
                              value: _Action.download,
                              child: Text(l.vectorDownload)),
                        if (info != null && !outdated)
                          PopupMenuItem(
                              value: _Action.redo,
                              child: Text(l.bookVectorRedo)),
                        if (info != null)
                          PopupMenuItem(
                              value: _Action.clear, child: Text(l.indexClear)),
                      ]),
          ]),
          if (book.author.isNotEmpty)
            Text(book.author, style: Theme.of(context).textTheme.bodySmall),
          if (info == null)
            Text(l.indexMissing)
          else ...[
            Text(
                '${l.indexKeywordReady} · ${info.total} · ${l.bookVectorSize} ${indexSize(info.bytes)}'),
            if (outdated) Text(l.indexDifferentFile),
            for (final m in info.models.entries)
              if (m.key != model?.key)
                Text(
                    '${LocalModel.values.where((v) => v.key == m.key).firstOrNull?.title ?? l.indexOtherModel} · ${m.value} / ${info.total}'),
          ],
          if (model != null && !outdated && (info != null || running))
            Text('${model.title} · $done / $total'),
          if (_working == book.id || running)
            LinearProgressIndicator(
                value: running && total > 0 ? done / total : null),
          if (error != null)
            Text(error,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (running && !_batch.running)
            TextButton.icon(
                onPressed: _job.paused ? null : _job.pause,
                icon: const Icon(Icons.pause),
                label: Text(l.bookVectorPause))
          else if (!_selecting &&
              !running &&
              (needsBuild || outdated || error != null))
            TextButton.icon(
                onPressed: busy
                    ? null
                    : () => _run(book, outdated ? _Action.redo : _Action.build),
                icon: const Icon(Icons.play_arrow_outlined),
                label: Text(outdated
                    ? l.bookVectorRedo
                    : error != null
                        ? l.commonRetry
                        : done > 0
                            ? l.bookVectorContinue
                            : l.bookVectorBuild)),
        ]);
  }
}
