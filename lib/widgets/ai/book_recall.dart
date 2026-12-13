import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/recall.dart';
import 'package:anx_reader/widgets/ai/book_glossary.dart';
import 'package:flutter/material.dart';

class BookRecallPanel extends StatefulWidget {
  const BookRecallPanel(
      {super.key,
      required this.book,
      required this.locator,
      required this.initialTerm,
      required this.busy,
      required this.onReset,
      required this.onAsk});

  final Book book;
  final String locator;
  final String initialTerm;
  final bool busy;
  final VoidCallback onReset;
  final void Function(RecallQuery query, List<BookPassage> passages) onAsk;

  @override
  State<BookRecallPanel> createState() => _BookRecallPanelState();
}

class _BookRecallPanelState extends State<BookRecallPanel>
    with AutomaticKeepAliveClientMixin {
  late final _term = TextEditingController(text: widget.initialTerm.trim());
  final _aliases = TextEditingController();
  var _kind = RecallKind.person;
  bool _aliasVisible = false;
  bool _loading = false;
  int _revision = 0;
  RecallQuery? _query;
  RecallResult? _result;
  final _included = <int>{};
  String? _error;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    if (widget.initialTerm.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _revision == 0) _find();
      });
    }
  }

  @override
  void dispose() {
    _term.dispose();
    _aliases.dispose();
    super.dispose();
  }

  void _edit() {
    _revision++;
    widget.onReset();
    setState(() {
      _query = null;
      _result = null;
      _loading = false;
      _error = null;
      _included.clear();
    });
  }

  Future<void> _find() async {
    if (widget.busy || _term.text.trim().isEmpty) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _edit();
    final l = L10n.of(context);
    final id = _revision;
    final RecallQuery query;
    try {
      query = RecallQuery(_kind, _term.text, _aliases.text);
    } on FormatException {
      setState(() => _error = l.recallLimit);
      return;
    }
    setState(() => _loading = true);
    try {
      final result =
          await BookIndex.instance.recall(widget.book, widget.locator, query);
      if (!mounted || id != _revision) return;
      setState(() {
        _query = query;
        _result = result;
        if (result == null) {
          _error = l.recallUnavailable;
        } else if (result.count == 0) {
          _error = l.recallNone;
        } else {
          _included.addAll(Iterable.generate(result.passages.length));
        }
      });
    } catch (e) {
      if (mounted && id == _revision)
        setState(
            () => _error = e is NoBookText ? l.bookNoText : l.bookIndexError);
    } finally {
      if (mounted && id == _revision) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final person = _kind == RecallKind.person;
    final result = _result;
    final query = _query;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Wrap(spacing: 8, children: [
        for (final (kind, title) in [
          (RecallKind.person, l.recallPeople),
          (RecallKind.concept, l.recallIdeas)
        ])
          ChoiceChip(
              label: Text(title),
              selected: _kind == kind,
              showCheckmark: false,
              onSelected: widget.busy
                  ? null
                  : (_) {
                      if (_kind == kind) return;
                      _kind = kind;
                      if (_term.text.trim().isEmpty) {
                        _edit();
                      } else {
                        _find();
                      }
                    }),
      ]),
      const SizedBox(height: 6),
      Text(l.bookReadHint, style: theme.textTheme.bodySmall),
      const SizedBox(height: 14),
      TextField(
          controller: _term,
          enabled: !widget.busy,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
              hintText: person ? l.recallPersonHint : l.recallConceptHint,
              border: const OutlineInputBorder(),
              isDense: true,
              suffixIcon: IconButton(
                  icon: const Icon(Icons.add_circle_outline),
                  tooltip: l.recallAlias,
                  onPressed: widget.busy
                      ? null
                      : () => setState(() => _aliasVisible = true))),
          onChanged: (_) => _edit(),
          onSubmitted: (_) => _find()),
      if (_aliasVisible)
        Padding(
            padding: const EdgeInsets.only(top: 10),
            child: TextField(
                controller: _aliases,
                enabled: !widget.busy,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                    labelText: l.recallAlias,
                    hintText: l.recallAliasHint,
                    border: const OutlineInputBorder(),
                    isDense: true,
                    suffixIcon: IconButton(
                        tooltip: MaterialLocalizations.of(context)
                            .closeButtonTooltip,
                        onPressed: widget.busy
                            ? null
                            : () {
                                _aliases.clear();
                                _aliasVisible = false;
                                _edit();
                              },
                        icon: const Icon(Icons.close))),
                onChanged: (_) => _edit(),
                onSubmitted: (_) => _find())),
      const SizedBox(height: 8),
      Wrap(spacing: 8, children: [
        OutlinedButton.icon(
            icon: const Icon(Icons.search, size: 18),
            label: Text(l.recallFind),
            onPressed: widget.busy || _loading || _term.text.trim().isEmpty
                ? null
                : _find),
        if (!widget.book.isPdf)
          TextButton.icon(
              icon: const Icon(Icons.translate, size: 18),
              label: Text(l.recallGlossary),
              onPressed: widget.busy
                  ? null
                  : () => showBookGlossary(context, widget.book,
                      term: _term.text.trim())),
      ]),
      if (_loading) const LinearProgressIndicator(),
      if (_error != null)
        Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(_error!)),
      if (query != null && result != null && result.count > 0) ...[
        const Divider(height: 24),
        Text(
            '${l.recallMentions} ${result.count}   ·   ${l.recallIncluded} ${_included.length}',
            style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(l.recallChoose, style: theme.textTheme.bodySmall),
        for (final (i, p) in result.passages.indexed)
          ExpansionTile(
              key: ValueKey((_revision, i)),
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(bottom: 6),
              leading: Checkbox(
                  value: _included.contains(i),
                  onChanged: widget.busy
                      ? null
                      : (value) {
                          widget.onReset();
                          setState(() {
                            if (value == true) {
                              _included.add(i);
                            } else {
                              _included.remove(i);
                            }
                          });
                        }),
              title: Text(
                  [
                    if (i == 0) l.recallFirst,
                    if (i == result.passages.length - 1 && i != 0)
                      l.recallLatest,
                    if (!person && query.defines(p.text)) l.recallDefinition,
                    p.chapter,
                  ].join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelLarge
                      ?.copyWith(color: theme.colorScheme.primary)),
              subtitle: _preview(query, p.text, theme),
              children: [
                SelectableText(p.text),
                Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: TextButton.icon(
                        icon: const Icon(Icons.menu_book_outlined),
                        onPressed: widget.busy
                            ? null
                            : () => Navigator.pop(context, p),
                        label: Text(l.bookEvidenceOpen))),
              ]),
        const SizedBox(height: 8),
        FilledButton.icon(
            icon: const Icon(Icons.auto_awesome_outlined, size: 18),
            onPressed: widget.busy || _included.isEmpty
                ? null
                : () => widget.onAsk(query, [
                      for (final (i, p) in result.passages.indexed)
                        if (_included.contains(i)) p
                    ]),
            label: Text(person ? l.recallPersonAsk : l.recallIdeaAsk)),
      ],
    ]);
  }

  Widget _preview(RecallQuery query, String text, ThemeData theme) {
    final hit = query.match(text)!;
    final left = text.substring(0, hit.start).trimRight().runes.toList();
    final prefix = left.length > 12
        ? '…${String.fromCharCodes(left.skip(left.length - 12))}'
        : text.substring(0, hit.start);
    return Text.rich(
        TextSpan(children: [
          TextSpan(text: prefix),
          TextSpan(
              text: hit[0],
              style: TextStyle(
                  color: theme.colorScheme.primary,
                  fontWeight: FontWeight.bold,
                  backgroundColor: theme.colorScheme.primaryContainer)),
          TextSpan(text: text.substring(hit.end))
        ]),
        maxLines: 2,
        overflow: TextOverflow.ellipsis);
  }
}
