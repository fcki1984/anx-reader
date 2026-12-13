import 'dart:io';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/thematic_reading.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class ThematicReadingPage extends ConsumerStatefulWidget {
  const ThematicReadingPage({super.key});
  @override
  ConsumerState<ThematicReadingPage> createState() =>
      _ThematicReadingPageState();
}

class _Side {
  _Side(this.label);
  final String label;
  final term = TextEditingController();
  Book? book;
  TopicSource? found;
  String? error;
  final selected = <int>{};

  void clear() {
    found = null;
    error = null;
    selected.clear();
  }

  TopicSource get source => (
        book: found!.book,
        passages: [
          for (final (i, p) in found!.passages.indexed)
            if (selected.contains(i)) p
        ]
      );
}

class _ThematicReadingPageState extends ConsumerState<ThematicReadingPage> {
  final _sides = [_Side('A'), _Side('B')];
  final _question = TextEditingController();
  final _result = GlobalKey();
  final _passages = GlobalKey();
  bool _terms = false;
  bool _searching = false;
  bool _saved = false;
  CancelableLangchainRunner? _runner;
  bool get _busy => _searching || _runner != null;
  List<TopicPoint> _points = const [];
  String? _notice;

  @override
  void dispose() {
    _runner?.cancel();
    _question.dispose();
    for (final s in _sides) {
      s.term.dispose();
    }
    super.dispose();
  }

  void _reset({bool search = true}) {
    if (search) {
      for (final s in _sides) {
        s.clear();
      }
    }
    _points = const [];
    _notice = null;
    _saved = false;
  }

  void _reveal(GlobalKey key) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final result = key.currentContext;
      if (mounted && result != null) {
        Scrollable.ensureVisible(result,
            alignment: .08, duration: const Duration(milliseconds: 220));
      }
    });
  }

  Future<void> _pick(_Side side) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final other = _sides.firstWhere((s) => s != side).book;
    final chosen = await showModalBottomSheet<Book>(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        builder: (ctx) => Padding(
            padding:
                EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
            child: FractionallySizedBox(
                heightFactor: .82, child: _BookPicker(other: other))));
    if (!mounted || chosen == null || chosen.id == side.book?.id) return;
    setState(() {
      _reset();
      side.book = chosen;
      side.term.clear();
    });
  }

  Future<void> _search() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final l = L10n.of(context);
    setState(() {
      _reset();
      _searching = true;
    });
    for (final side in _sides) {
      final term = _terms ? side.term.text.trim() : '';
      try {
        final found = await findTopicPassages(
            side.book!, term.isEmpty ? _question.text.trim() : term);
        if (!mounted) return;
        side.found = found;
        side.selected.addAll(Iterable.generate(found.passages.length));
        if (found.passages.isEmpty) side.error = l.bookNoMatches;
      } on NoBookText {
        side.error = l.bookNoText;
      } catch (_) {
        side.error = l.bookIndexError;
      }
      if (!mounted) return;
    }
    setState(() {
      _searching = false;
      if (_sides.first.found != null &&
          _sides.first.found?.book.fingerprint ==
              _sides.last.found?.book.fingerprint) {
        _reset();
        _notice = l.topicNeedTwo;
      }
    });
    _reveal(_notice == null ? _passages : _result);
  }

  Future<void> _ask() async {
    final l = L10n.of(context);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final target = resolveAiProvider(loadAiProviders(), AiScenario.book);
    if (target == null || !target.hasValidKey || target.url.trim().isEmpty) {
      setState(() => _notice = l.aiSessionChooseModel);
      _reveal(_result);
      return;
    }
    final turn = ThematicReading(
        _question.text.trim(), _sides.first.source, _sides.last.source);
    final runner = CancelableLangchainRunner();
    bool active() => mounted && _runner == runner;
    setState(() => _runner = runner);
    try {
      final ok = await confirmSourceRequest(context, target, l.topicCompare, [
        Text(turn.question),
        for (final (label, s) in [('A', turn.a), ('B', turn.b)]) ...[
          const SizedBox(height: 12),
          Text('$label · ${s.book.title}',
              style: Theme.of(context).textTheme.titleMedium),
          for (final (i, p) in s.passages.indexed)
            sourceDetails('[$label${i + 1}] ${p.chapter}', p),
        ]
      ]);
      if (!ok || !active()) return;
      setState(() => _reset(search: false));
      for (final s in _sides) {
        if (!await _current(s)) {
          if (active()) setState(() => _notice = l.topicChanged);
          return;
        }
        if (!active()) return;
      }
      final points = await turn.compare(locale, target, runner);
      if (!active()) return;
      if (points.isEmpty) {
        setState(() => _notice = l.topicUnsupported);
        return;
      }
      setState(() => _points = points);
      try {
        await ref
            .read(aiHistoryProvider.notifier)
            .upsert(turn.history(target, points, l.topicRead));
        if (active()) setState(() => _saved = true);
      } catch (_) {
        if (active()) setState(() => _notice = l.bookEvidenceFailed);
      }
    } on FormatException {
      if (active()) setState(() => _notice = l.topicMismatch);
    } catch (_) {
      if (active()) setState(() => _notice = l.bookAiError);
    } finally {
      if (active()) {
        setState(() => _runner = null);
        if (_notice != null || _points.isNotEmpty) _reveal(_result);
      }
    }
  }

  Future<bool> _current(_Side side) async {
    try {
      final book = await bookDao.selectBookById(side.book!.id);
      return !book.isDeleted &&
          await topicFingerprint(book) == side.found!.book.fingerprint;
    } catch (_) {
      return false;
    }
  }

  Future<void> _open(_Side side, BookPassage passage) async {
    final valid = await _current(side);
    if (!mounted) return;
    if (!valid) {
      setState(() => _notice = L10n.of(context).topicChanged);
      _reveal(_result);
      return;
    }
    await pushToReadingPage(ref, context, side.book!, cfi: passage.locator);
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final ready =
        _sides.every((s) => s.book != null) && _question.text.trim().isNotEmpty;
    final results =
        !_searching && _sides.any((s) => s.found != null || s.error != null);
    final compare = _sides.every((s) => s.selected.isNotEmpty);
    return Scaffold(
        appBar: AppBar(title: Text(l.topicRead)),
        body: SafeArea(
            child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 760),
                    child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(18, 8, 18, 40),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(l.topicGuide,
                                  style: theme.textTheme.bodyMedium),
                              const SizedBox(height: 20),
                              TextField(
                                  controller: _question,
                                  enabled: !_busy,
                                  minLines: 1,
                                  maxLines: 4,
                                  decoration: InputDecoration(
                                      labelText: l.topicQuestion,
                                      hintText: l.topicExample,
                                      border: const OutlineInputBorder()),
                                  onChanged: (_) => setState(_reset)),
                              const SizedBox(height: 12),
                              for (final side in _sides)
                                Card.filled(
                                    margin: const EdgeInsets.only(bottom: 8),
                                    child: ListTile(
                                        enabled: !_busy,
                                        onTap: () => _pick(side),
                                        leading: side.book == null
                                            ? CircleAvatar(
                                                child: Text(side.label))
                                            : BookCover(
                                                book: side.book!,
                                                width: 34,
                                                height: 50,
                                                radius: 4),
                                        title: Text(
                                            side.book == null
                                                ? (side == _sides.first
                                                    ? l.topicFirst
                                                    : l.topicSecond)
                                                : '${side.label} · ${side.book!.title}',
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis),
                                        subtitle: side.book == null
                                            ? null
                                            : Text(side.book!.author,
                                                maxLines: 1,
                                                overflow:
                                                    TextOverflow.ellipsis),
                                        trailing:
                                            const Icon(Icons.chevron_right))),
                              Align(
                                  alignment: AlignmentDirectional.centerStart,
                                  child: TextButton.icon(
                                      onPressed: _busy
                                          ? null
                                          : () => setState(() {
                                                _terms = !_terms;
                                                if (_sides.any((s) => s
                                                    .term.text
                                                    .trim()
                                                    .isNotEmpty)) {
                                                  _reset();
                                                }
                                              }),
                                      icon: Icon(
                                          _terms
                                              ? Icons.expand_less
                                              : Icons.tune,
                                          size: 18),
                                      label: Text(l.topicKeywords))),
                              if (_terms)
                                for (final side in _sides)
                                  Padding(
                                      padding:
                                          const EdgeInsets.only(bottom: 12),
                                      child: TextField(
                                          controller: side.term,
                                          enabled: !_busy,
                                          onChanged: (_) => setState(_reset),
                                          decoration: InputDecoration(
                                              labelText: side.label,
                                              hintText: l.topicTerm,
                                              border:
                                                  const OutlineInputBorder()))),
                              FilledButton.tonalIcon(
                                  icon: const Icon(Icons.search),
                                  label: Text(l.topicSearch),
                                  onPressed: ready && !_busy ? _search : null),
                              if (_searching) ...[
                                const LinearProgressIndicator(),
                                Text(l.bookSearching)
                              ],
                              SizedBox(key: _passages, height: 16),
                              if (results) ...[
                                Text(l.topicChoose,
                                    style: theme.textTheme.bodySmall),
                                for (final side in _sides)
                                  _section(side, l, theme),
                                const SizedBox(height: 12),
                                if (_runner == null)
                                  FilledButton.icon(
                                      icon: const Icon(
                                          Icons.auto_awesome_outlined),
                                      label: Text(l.topicAsk),
                                      onPressed: compare ? _ask : null)
                                else ...[
                                  const LinearProgressIndicator(),
                                  TextButton(
                                      onPressed: () {
                                        _runner?.cancel();
                                        setState(() => _runner = null);
                                      },
                                      child: Text(l.commonCancel))
                                ],
                              ],
                              SizedBox(key: _result, height: 12),
                              if (_notice != null)
                                Text(_notice!,
                                    style: theme.textTheme.bodyMedium),
                              if (_saved)
                                Text(l.topicSaved,
                                    style: theme.textTheme.bodySmall),
                              for (final point in _points)
                                Card.filled(
                                    margin: const EdgeInsets.only(top: 12),
                                    child: Padding(
                                        padding: const EdgeInsets.all(14),
                                        child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.stretch,
                                            children: [
                                              SelectableText(point.text,
                                                  style: theme
                                                      .textTheme.bodyLarge
                                                      ?.copyWith(height: 1.55)),
                                              const SizedBox(height: 6),
                                              TopicCitationButton(
                                                  citation: point.a),
                                              TopicCitationButton(
                                                  citation: point.b),
                                            ]))),
                            ]))))));
  }

  Widget _section(_Side side, L10n l, ThemeData theme) {
    final entries = side.found?.passages ?? const <BookPassage>[];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SizedBox(height: 18),
      Text('${side.label} · ${side.book!.title}',
          style: theme.textTheme.titleMedium
              ?.copyWith(color: theme.colorScheme.primary)),
      if (side.error != null) Text(side.error!),
      for (final (i, p) in entries.indexed)
        ExpansionTile(
            key: ObjectKey(p),
            tilePadding: EdgeInsets.zero,
            leading: Checkbox(
                value: side.selected.contains(i),
                onChanged: _busy
                    ? null
                    : (value) => setState(() {
                          _reset(search: false);
                          if (value == true) {
                            side.selected.add(i);
                          } else {
                            side.selected.remove(i);
                          }
                        })),
            title:
                Text(p.chapter, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle:
                Text(p.text, maxLines: 2, overflow: TextOverflow.ellipsis),
            children: [
              SelectableText(p.text),
              TextButton.icon(
                  icon: const Icon(Icons.menu_book_outlined),
                  label: Text(l.bookEvidenceOpen),
                  onPressed: _busy ? null : () => _open(side, p))
            ]),
    ]);
  }
}

class _BookPicker extends StatefulWidget {
  const _BookPicker({required this.other});
  final Book? other;
  @override
  State<_BookPicker> createState() => _BookPickerState();
}

class _BookPickerState extends State<_BookPicker> {
  late final _books = bookDao.selectNotDeleteBooks();
  String _query = '';
  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return SafeArea(
        child: Column(children: [
      Padding(
          padding: const EdgeInsets.all(16),
          child: TextField(
              decoration: InputDecoration(
                  hintText: l.topicPick,
                  prefixIcon: const Icon(Icons.search),
                  border: const OutlineInputBorder()),
              onChanged: (s) =>
                  setState(() => _query = s.trim().toLowerCase()))),
      Expanded(
          child: FutureBuilder<List<Book>>(
              future: _books,
              builder: (ctx, snapshot) {
                if (snapshot.hasError) {
                  return Center(child: Text(l.bookIndexError));
                }
                if (!snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                final shown = snapshot.data!
                    .where((b) =>
                        b.id != widget.other?.id &&
                        BookIndex.supports(b) &&
                        '${b.title} ${b.author}'.toLowerCase().contains(_query))
                    .toList();
                if (shown.isEmpty) {
                  return Center(
                      child: Padding(
                          padding: const EdgeInsets.all(20),
                          child: Text(l.topicNoBooks)));
                }
                return ListView.builder(
                    itemCount: shown.length,
                    itemBuilder: (ctx, i) {
                      final book = shown[i];
                      final local = File(book.fileFullPath).existsSync();
                      return ListTile(
                          leading: BookCover(
                              book: book, width: 34, height: 50, radius: 4),
                          title: Text(book.title,
                              maxLines: 2, overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                              local ? book.author : l.indexMissingFile,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                          enabled: local,
                          onTap: () => Navigator.pop(context, book));
                    });
              })),
    ]));
  }
}
