import 'dart:io';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:flutter/material.dart';

enum _Action { build, redo, clear }

class BookIndexesPage extends StatefulWidget {
  const BookIndexesPage({super.key, required this.model});
  final LocalModel? model;

  @override
  State<BookIndexesPage> createState() => _BookIndexesPageState();
}

class _BookIndexesPageState extends State<BookIndexesPage> {
  final _index = BookIndex.instance;
  final _job = LocalIndex.instance;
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
    _load();
  }

  @override
  void dispose() {
    _job.removeListener(_jobChanged);
    super.dispose();
  }

  void _jobChanged() {
    if (!_job.busy && _working == null) {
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
    if (_working != null || _job.busy) return;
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
      appBar: AppBar(title: Text(l.manageBookIndexes)),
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
                                          Text(l.indexListHint,
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .bodySmall),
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
    final busy = _working != null || _job.busy;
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
            Expanded(
                child: Text(book.title,
                    style: Theme.of(context).textTheme.titleMedium)),
            if (info != null)
              PopupMenuButton<_Action>(
                  enabled: !busy,
                  onSelected: (action) => _run(book, action),
                  itemBuilder: (_) => [
                        if (!outdated)
                          PopupMenuItem(
                              value: _Action.redo,
                              child: Text(l.bookVectorRedo)),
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
                '${l.indexKeywordReady} · ${info.total} · ${l.bookVectorSize} ${_size(info.bytes)}'),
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
          if (running)
            TextButton.icon(
                onPressed: _job.paused ? null : _job.pause,
                icon: const Icon(Icons.pause),
                label: Text(l.bookVectorPause))
          else if (needsBuild || outdated || error != null)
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

  String _size(int bytes) => bytes < 1024
      ? '$bytes B'
      : bytes < 1048576
          ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
          : '${(bytes / 1048576).toStringAsFixed(2)} MiB';
}
