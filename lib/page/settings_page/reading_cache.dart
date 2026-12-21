import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/storage_info.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class ReadingCacheTile extends AbstractSettingsTile {
  const ReadingCacheTile({super.key, this.audioFirst = false});

  final bool audioFirst;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return SettingsTile.navigation(
      leading: const Icon(Icons.offline_pin_outlined),
      title: Text(l.readingCacheTitle),
      description:
          Text(audioFirst ? l.readingCacheAudio : l.readingCacheSummary),
      onPressed: (context) {
        final page = ReadingCachePage(audioFirst: audioFirst);
        Navigator.push<void>(
            context,
            Prefs().eInkMode
                ? PageRouteBuilder<void>(
                    transitionDuration: Duration.zero,
                    reverseTransitionDuration: Duration.zero,
                    pageBuilder: (_, __, ___) => page)
                : MaterialPageRoute<void>(builder: (_) => page));
      },
    );
  }
}

class ReadingCachePage extends ConsumerStatefulWidget {
  const ReadingCachePage({super.key, this.audioFirst = false});

  final bool audioFirst;

  @override
  ConsumerState<ReadingCachePage> createState() => _ReadingCacheState();
}

class _ReadingCacheState extends ConsumerState<ReadingCachePage> {
  final cache = ReadingCache.instance;
  Map<String, String> titles = {};
  List<MapEntry<String, ReadingCacheUsage>> books = [];
  bool busy = true;
  bool failed = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh([Future<void> Function()? change]) async {
    setState(() {
      busy = true;
      failed = false;
    });
    try {
      if (change != null) {
        await change();
        if (mounted) ref.invalidate(storageInfoProvider);
      }
      books = (await cache.usage()).entries.toList();
      if (books.isNotEmpty && titles.isEmpty) {
        titles = {
          for (final book in await bookDao.selectNotDeleteBooks())
            cacheBookHash(book): book.title,
        };
      }
    } catch (_) {
      failed = true;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  String _size(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < ReadingCache.mb) return '${(bytes / 1024).ceil()} KB';
    return '${(bytes / ReadingCache.mb).toStringAsFixed(1)} MB';
  }

  String _amount(ReadingCacheKind kind, ReadingCacheUsage usage) =>
      kind == ReadingCacheKind.audio
          ? _size(usage.audioBytes)
          : L10n.of(context).readingCacheEntries(usage.translations);

  String _label(ReadingCacheKind kind) => kind == ReadingCacheKind.audio
      ? L10n.of(context).readingCacheAudio
      : L10n.of(context).readingCacheTranslations;

  int _value(ReadingCacheKind kind, ReadingCacheUsage usage) =>
      kind == ReadingCacheKind.audio ? usage.audioBytes : usage.translations;

  Future<void> _clear(
      String? book, String name, ReadingCacheUsage usage) async {
    final l = L10n.of(context);
    final available = ReadingCacheKind.values
        .where((kind) => _value(kind, usage) > 0)
        .toSet();
    final selected = widget.audioFirst
        ? available.where((kind) => kind == ReadingCacheKind.audio).toSet()
        : {...available};
    final confirmed = await showDialog<bool>(
      context: context,
      animationStyle: Prefs().eInkMode ? AnimationStyle.noAnimation : null,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          scrollable: true,
          title: Text(l.storageClearCache),
          content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(name, style: Theme.of(context).textTheme.titleMedium),
                for (final kind in available)
                  CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(_label(kind)),
                      subtitle: Text(_amount(kind, usage)),
                      value: selected.contains(kind),
                      onChanged: (enabled) => update(() {
                            if (enabled == true) {
                              selected.add(kind);
                            } else {
                              selected.remove(kind);
                            }
                          })),
                const SizedBox(height: 8),
                Text(l.readingCacheWarning),
              ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(l.commonCancel)),
            FilledButton(
                onPressed: selected.isEmpty
                    ? null
                    : () => Navigator.pop(context, true),
                child: Text(l.commonConfirm))
          ],
        ),
      ),
    );
    if (!mounted || confirmed != true) return;
    await _refresh(() => cache.clear(
        book: book, kind: selected.length == 1 ? selected.single : null));
  }

  Future<void> _change(ReadingCacheKind kind, int value, int used) async {
    if (value == cache.limit(kind)) return;
    if (value < used) {
      final l = L10n.of(context);
      final yes = await showDialog<bool>(
          context: context,
          animationStyle: Prefs().eInkMode ? AnimationStyle.noAnimation : null,
          builder: (context) => AlertDialog(
                  scrollable: true,
                  title: Text(l.readingCacheReduce),
                  content: Text(
                      '${_label(kind)} · ${_limit(kind, value)}\n\n${l.readingCacheWarning}'),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: Text(l.commonCancel)),
                    FilledButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: Text(l.commonConfirm)),
                  ]));
      if (!mounted || yes != true) return;
    }
    await _refresh(() => cache.setLimit(kind, value));
  }

  String _limit(ReadingCacheKind kind, int value) {
    final l = L10n.of(context);
    if (value == 0) return l.readingCacheDisabled;
    return kind == ReadingCacheKind.audio
        ? '${value ~/ ReadingCache.mb} MB'
        : l.readingCacheEntries(value);
  }

  Widget _control(ReadingCacheKind kind, ReadingCacheUsage total) {
    final l = L10n.of(context);
    final audio = kind == ReadingCacheKind.audio;
    final limit = cache.limit(kind);
    final used = _value(kind, total);
    final options = audio
        ? [
            for (final mb in [0, 64, 128, 256, 512, 1024, 2048])
              mb * ReadingCache.mb
          ]
        : [0, 1000, 5000, 10000, 20000, 50000];
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Icon(audio ? Icons.headphones : Icons.translate),
            const SizedBox(width: 8),
            Expanded(
                child: Text(_label(kind),
                    style: Theme.of(context).textTheme.titleMedium)),
            const SizedBox(width: 4),
            Text(_amount(kind, total)),
          ]),
          const SizedBox(height: 12),
          LinearProgressIndicator(
              borderRadius: BorderRadius.circular(8),
              value: limit == 0 ? 0 : (used / limit).clamp(0, 1)),
          const SizedBox(height: 4),
          Row(children: [
            Expanded(child: Text(l.readingCacheLimit)),
            Flexible(
              flex: 2,
              child: PopupMenuButton<int>(
                initialValue: limit,
                onSelected: (v) => _change(kind, v, used),
                itemBuilder: (_) => [
                  for (final v in options)
                    PopupMenuItem(value: v, child: Text(_limit(kind, v)))
                ],
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Flexible(
                        child: Text(_limit(kind, limit),
                            style: TextStyle(
                                color: Theme.of(context).colorScheme.primary))),
                    const Icon(Icons.arrow_drop_down),
                  ]),
                ),
              ),
            )
          ]),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final total = (
      audioBytes: books.fold<int>(0, (n, b) => n + b.value.audioBytes),
      translations: books.fold<int>(0, (n, b) => n + b.value.translations),
    );
    return Scaffold(
      appBar: AppBar(title: Text(l.readingCacheTitle)),
      body: SafeArea(
        child: busy
            ? const Center(child: CircularProgressIndicator.adaptive())
            : failed
                ? Center(
                    child: TextButton.icon(
                        onPressed: _refresh,
                        icon: const Icon(Icons.refresh),
                        label: Text('${l.commonError} · ${l.commonRetry}')))
                : Center(
                    child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 680),
                        child: ListView.builder(
                          padding: const EdgeInsets.all(16),
                          itemCount: books.length + 1,
                          itemBuilder: (context, i) {
                            if (i == 0) {
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  for (final kind in ReadingCacheKind.values)
                                    _control(kind, total),
                                  Text(l.readingCacheHint,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodyMedium),
                                  if (books.isNotEmpty) ...[
                                    const Divider(height: 32),
                                    Row(children: [
                                      Expanded(
                                          child: Text(l.readingCacheBooks,
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .titleMedium)),
                                      TextButton(
                                          onPressed: () => _clear(
                                              null, l.readingCacheAll, total),
                                          child: Text(l.storageClearCache)),
                                    ]),
                                  ],
                                ],
                              );
                            }
                            final entry = books[i - 1];
                            final name = titles[entry.key] ??
                                '${l.readingCacheOther} $i';
                            return ListTile(
                                contentPadding: EdgeInsets.zero,
                                title: Text(name,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis),
                                subtitle: Text([
                                  for (final kind in ReadingCacheKind.values)
                                    if (_value(kind, entry.value) > 0)
                                      '${_label(kind)} ${_amount(kind, entry.value)}',
                                ].join(' · ')),
                                trailing: IconButton(
                                    tooltip: l.storageClearCache,
                                    onPressed: () =>
                                        _clear(entry.key, name, entry.value),
                                    icon: const Icon(Icons.delete_outline)));
                          },
                        ))),
      ),
    );
  }
}
