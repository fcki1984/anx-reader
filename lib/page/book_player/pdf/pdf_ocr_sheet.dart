import 'dart:typed_data';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/pdf_ocr/mineru.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_batch.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:flutter/material.dart';

import 'pdf_ocr_session.dart';

enum _Scope { current, range, all }

class PdfOcrSheet extends StatefulWidget {
  const PdfOcrSheet({super.key, required this.session, required this.page});

  final PdfOcrSession session;
  final int page;

  @override
  State<PdfOcrSheet> createState() => _PdfOcrSheetState();
}

class _PdfOcrSheetState extends State<PdfOcrSheet> {
  final _url = TextEditingController();
  final _token = TextEditingController();
  final _range = TextEditingController();
  PdfOcrSession get session => widget.session;
  OcrBatch get batch => session.batch;
  bool _loading = true;
  bool _failed = false;
  bool _installed = false;
  bool _remote = false;
  _Scope _scope = _Scope.current;
  OcrPage? _result;

  @override
  void initState() {
    super.initState();
    _remote = batch.pending && batch.remote;
    batch.addListener(_changed);
    _load(config: true);
  }

  void _changed() {
    setState(() {});
    if (!batch.running) _load();
  }

  Future<void> _load({bool config = false}) async {
    try {
      if (config) {
        final saved = await session.readConfig();
        if (!mounted) return;
        _url.text = saved.url;
        _token.text = saved.token;
      }
      _result = await session.store.read(widget.page);
      _installed = await session.local.isInstalled();
      _failed = false;
    } catch (_) {
      _failed = true;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    batch.removeListener(_changed);
    _url.dispose();
    _token.dispose();
    _range.dispose();
    super.dispose();
  }

  List<int>? get _pages {
    if (batch.pending) return batch.remaining;
    return switch (_scope) {
      _Scope.current => [widget.page],
      _Scope.range => parseOcrPages(_range.text, batch.totalPages),
      _Scope.all => List.generate(batch.totalPages, (i) => i + 1),
    };
  }

  Future<void> _start(List<int> pages) async {
    final url = _url.text.trim();
    final token = _token.text.trim();
    if (_remote) {
      final l = L10n.of(context);
      if (!MineruOcr.validConfig(url: url, token: token)) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            content: Text(l.pdfOcrConfigError),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx), child: Text(l.commonOk))
            ],
          ),
        );
        return;
      }
      if (!await _confirm(l.pdfOcrAgree,
          '$url\n\n${_preview(pages)}\n\n${pages.length == batch.totalPages ? l.pdfOcrUploadAll : l.pdfOcrUpload}')) {
        return;
      }
      if (!mounted) return;
    }
    await session.start(pages, remote: _remote, url: url, token: token);
    if (mounted) setState(() {});
  }

  Future<bool> _confirm(String title, String info) async {
    final l = L10n.of(context);
    return await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(title),
            scrollable: true,
            content: Text(info),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(l.commonCancel)),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(title)),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _clear() async {
    final l = L10n.of(context);
    if (!await _confirm(l.pdfOcrClear, l.pdfOcrKeep) || !mounted) return;
    try {
      await session.store.clearMachineCache();
      await batch.discard();
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<void> _compare(OcrPage result) async {
    try {
      final bytes = await session.render(widget.page);
      if (!mounted) return;
      final source = session.document.pages[widget.page - 1];
      final edits = await Navigator.push<List<OcrLine>>(
          context,
          MaterialPageRoute(
            builder: (_) => _CorrectionPage(
              lines: result.lines,
              image: bytes,
              aspectRatio: source.width / source.height,
            ),
          ));
      if (edits == null || !mounted) return;
      await session.store.save(widget.page, edits, corrected: true);
      if (mounted) await _load();
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  String _preview(List<int> pages) {
    final l = L10n.of(context);
    return '${l.pdfOcrPages}  ${formatOcrPages(pages)}  ·  ${l.pdfOcrTotal}  ${pages.length}';
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final pages = _pages;
    final result = _result;
    final single = pages?.length == 1 && pages?.first == widget.page;
    final error = TextStyle(color: theme.colorScheme.error);
    return SafeArea(
      child: Padding(
        padding:
            EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          shrinkWrap: true,
          children: [
            Row(children: [
              Expanded(
                  child:
                      Text(l.pdfOcrTitle, style: theme.textTheme.titleLarge)),
              Text('${widget.page} / ${batch.totalPages}'),
              CloseButton(onPressed: () => Navigator.pop(context)),
            ]),
            if (_loading)
              const LinearProgressIndicator()
            else ...[
              if (_failed || session.storageFailed)
                Text(l.pdfOcrError, style: error),
              if (session.installFailed)
                Text(l.pdfOcrInstallError, style: error),
              if (batch.total > 0) ...[
                const SizedBox(height: 8),
                Text(
                    '${batch.running ? l.pdfOcrProgress : batch.pending ? l.pdfOcrPaused : l.pdfOcrDone}  ${batch.completed} / ${batch.total}'),
                const SizedBox(height: 6),
                ValueListenableBuilder<double?>(
                  valueListenable: session.download,
                  builder: (context, progress, _) => progress == null
                      ? LinearProgressIndicator(
                          value: batch.completed / batch.total)
                      : Column(children: [
                          Text('RapidOCR  ${(progress * 100).round()}%'),
                          LinearProgressIndicator(value: progress),
                        ]),
                ),
                if (batch.failed.isNotEmpty && !batch.running)
                  Text(l.pdfOcrError, style: error),
                if (batch.failed.isNotEmpty)
                  Text('${l.pdfOcrFailed}  ${formatOcrPages(batch.failed)}',
                      style: error),
                if (batch.running)
                  Text(batch.remote ? l.pdfOcrRemote : l.pdfOcrLocal),
                if (batch.running)
                  OutlinedButton(
                    onPressed: batch.pausing ? null : batch.pause,
                    child:
                        Text(batch.pausing ? l.pdfOcrPausing : l.commonPause),
                  ),
              ],
              if (!batch.running) ...[
                if (result != null) ...[
                  const SizedBox(height: 12),
                  if (result.lines.isEmpty)
                    Text(l.pdfOcrEmpty)
                  else ...[
                    Text(result.lines.map((line) => line.text).join(' '),
                        maxLines: 3, overflow: TextOverflow.ellipsis),
                    if (result.corrected) Text(l.pdfOcrCorrected),
                    if (result.lines.any((line) => line.box.isEmpty))
                      Text(l.pdfOcrNoBox, style: theme.textTheme.bodySmall),
                    if (result.lines.any((line) => !line.box.isEmpty))
                      Text(l.pdfOcrHint, style: theme.textTheme.bodySmall),
                    Wrap(spacing: 8, children: [
                      if (result.lines.any((line) => !line.box.isEmpty))
                        FilledButton.tonal(
                            onPressed: () => Navigator.pop(context),
                            child: Text(l.pdfOcrReady)),
                      OutlinedButton(
                          onPressed: () => _compare(result),
                          child: Text(l.pdfOcrCompare)),
                    ]),
                  ],
                  const Divider(),
                ],
                if (!batch.pending) ...[
                  Wrap(spacing: 8, children: [
                    for (final remote in [false, true])
                      ChoiceChip(
                        label: Text(remote ? l.pdfOcrRemote : l.pdfOcrLocal),
                        selected: _remote == remote,
                        onSelected: (_) => setState(() => _remote = remote),
                      ),
                  ]),
                  const SizedBox(height: 10),
                  Text(l.pdfOcrScope, style: theme.textTheme.labelLarge),
                  Wrap(spacing: 8, children: [
                    for (final option in _Scope.values)
                      ChoiceChip(
                        label: Text([
                          l.pdfOcrPage,
                          l.pdfOcrRange,
                          l.pdfOcrAll
                        ][option.index]),
                        selected: _scope == option,
                        onSelected: (_) => setState(() => _scope = option),
                      ),
                  ]),
                  if (_scope == _Scope.range)
                    TextField(
                      controller: _range,
                      maxLength: 160,
                      decoration: InputDecoration(
                          labelText: l.pdfOcrPages,
                          hintText: '37-52, 80',
                          errorText: pages == null ? l.pdfOcrInvalid : null,
                          errorMaxLines: 3),
                      onChanged: (_) => setState(() {}),
                    ),
                ] else
                  Text(_remote ? l.pdfOcrRemote : l.pdfOcrLocal),
                if (_remote) ...[
                  TextField(
                    controller: _url,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    onChanged: (_) => _token.clear(),
                    decoration: InputDecoration(labelText: l.pdfOcrUrl),
                  ),
                  TextField(
                    controller: _token,
                    obscureText: true,
                    enableSuggestions: false,
                    autocorrect: false,
                    decoration: InputDecoration(labelText: l.pdfOcrToken),
                  ),
                  Row(children: [
                    Expanded(
                        child: Text(l.pdfOcrConfigInfo,
                            style: theme.textTheme.bodySmall)),
                    TextButton(
                      onPressed: () async {
                        final url = _url.text.trim();
                        final token = _token.text.trim();
                        if (token.isNotEmpty &&
                            !MineruOcr.validConfig(url: url, token: token)) {
                          ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(l.pdfOcrConfigError)));
                          return;
                        }
                        try {
                          await OcrStore.saveConfig(url: url, token: token);
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(l.commonSaved)));
                          }
                        } catch (_) {
                          if (mounted) setState(() => _failed = true);
                        }
                      },
                      child: Text(l.commonSave),
                    ),
                  ]),
                ],
                const SizedBox(height: 10),
                if (pages != null)
                  Text(_preview(pages), style: theme.textTheme.titleSmall),
                Text(_remote
                    ? pages?.length == batch.totalPages
                        ? l.pdfOcrUploadAll
                        : l.pdfOcrUpload
                    : l.pdfOcrLocalInfo),
                Text(l.pdfOcrSkip, style: theme.textTheme.bodySmall),
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: pages == null ||
                          (single &&
                              result?.corrected == true &&
                              !batch.pending)
                      ? null
                      : () => _start(pages),
                  child: Text(
                      !_remote && !_installed
                          ? l.pdfOcrDownload
                          : batch.failed.isNotEmpty
                              ? l.commonRetry
                              : batch.pending
                                  ? l.pdfOcrResume
                                  : single && result != null
                                      ? l.pdfOcrReplace
                                      : l.pdfOcrStart,
                      textAlign: TextAlign.center),
                ),
                if (batch.pending)
                  TextButton(
                      onPressed: () async {
                        try {
                          await batch.discard();
                        } catch (_) {
                          if (mounted) setState(() => _failed = true);
                        }
                      },
                      child: Text(l.pdfOcrStop))
                else
                  TextButton(onPressed: _clear, child: Text(l.pdfOcrClear)),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _CorrectionPage extends StatefulWidget {
  const _CorrectionPage(
      {required this.lines, required this.image, required this.aspectRatio});

  final List<OcrLine> lines;
  final Uint8List image;
  final double aspectRatio;

  @override
  State<_CorrectionPage> createState() => _CorrectionPageState();
}

class _CorrectionPageState extends State<_CorrectionPage> {
  late final _lines = List.of(widget.lines);

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(l.pdfOcrCompare),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, _lines),
            child: Text(l.commonSave),
          ),
        ],
      ),
      body: ListView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: _lines.length,
        itemBuilder: (_, index) {
          final original = widget.lines[index];
          final box = original.box
              .inflate(.004)
              .intersect(const Rect.fromLTWH(0, 0, 1, 1));
          return Padding(
            padding: const EdgeInsets.only(bottom: 24),
            child: Column(children: [
              if (!original.box.isEmpty && !box.isEmpty)
                LayoutBuilder(builder: (_, constraints) {
                  final width = (constraints.maxWidth / box.width)
                      .clamp(0, 144 * widget.aspectRatio / box.height)
                      .toDouble();
                  final height = width / widget.aspectRatio;
                  return SizedBox(
                    width: width * box.width,
                    height: height * box.height,
                    child: Stack(children: [
                      Positioned(
                        left: -box.left * width,
                        top: -box.top * height,
                        width: width,
                        height: height,
                        child: Image.memory(widget.image, fit: BoxFit.fill),
                      ),
                    ]),
                  );
                }),
              TextFormField(
                initialValue: _lines[index].text,
                maxLines: null,
                decoration:
                    InputDecoration(labelText: '${l.pdfOcrLine} ${index + 1}'),
                onChanged: (text) => _lines[index] = OcrLine(
                  text: text,
                  box: original.box,
                  charBoxes: text.runes.length == original.text.runes.length
                      ? original.charBoxes
                      : const [],
                ),
              ),
            ]),
          );
        },
      ),
    );
  }
}
