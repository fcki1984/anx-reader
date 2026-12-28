import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/ocr.dart';
import 'package:anx_reader/page/settings_page/settings_page.dart';
import 'package:anx_reader/service/pdf_ocr/mineru.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_batch.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:anx_reader/service/pdf_ocr/vision_ocr.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'pdf_region_recognition.dart';
import 'pdf_ocr_area.dart';
import 'pdf_ocr_session.dart';

enum _Scope { current, range, all, area }

class PdfOcrSheet extends StatefulWidget {
  const PdfOcrSheet(
      {super.key,
      required this.session,
      required this.page,
      this.allowCopy = true});

  final PdfOcrSession session;
  final int page;
  final bool allowCopy;

  @override
  State<PdfOcrSheet> createState() => _PdfOcrSheetState();
}

class _PdfOcrSheetState extends State<PdfOcrSheet> {
  String _url = '';
  String _token = '';
  final _range = TextEditingController();
  PdfOcrSession get session => widget.session;
  OcrBatch get batch => session.batch;
  bool _loading = true;
  bool _failed = false;
  bool _installed = false;
  OcrEngine _engine = OcrEngine.local;
  bool get _remote => _engine == OcrEngine.mineru;
  bool get _vision => _engine == OcrEngine.vision;
  bool _starting = false;
  _Scope _scope = _Scope.current;
  OcrPage? _result;

  @override
  void initState() {
    super.initState();
    if (batch.pending) {
      _engine = batch.vision
          ? OcrEngine.vision
          : batch.remote
              ? OcrEngine.mineru
              : OcrEngine.local;
    }
    batch.addListener(_changed);
    CloudServiceProfile.changes.addListener(_profileChanged);
    _load(config: true);
  }

  void _profileChanged() {
    if (mounted) setState(() {});
  }

  void _changed() {
    setState(() {});
    if (!batch.running) _load();
  }

  Future<void> _load({bool config = false, bool keepEngine = false}) async {
    try {
      if (config) {
        final saved = await session.readConfig();
        if (!mounted) return;
        _url = saved.url;
        _token = saved.token;
        if (!keepEngine && !batch.pending) {
          _engine = saved.engine;
        }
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
    CloudServiceProfile.changes.removeListener(_profileChanged);
    _range.dispose();
    super.dispose();
  }

  List<int>? get _pages {
    if (batch.pending) return batch.remaining;
    return switch (_scope) {
      _Scope.current || _Scope.area => [widget.page],
      _Scope.range => parseOcrPages(_range.text, batch.totalPages),
      _Scope.all => List.generate(batch.totalPages, (i) => i + 1),
    };
  }

  // A dismissed bottom sheet stays mounted until the exit transition ends.
  bool get _active => ModalRoute.isCurrentOf(context) == true;

  Future<void> _start(List<int> pages) async {
    if (_starting) return;
    final l = L10n.of(context);
    final remote = _remote;
    final vision = _vision;
    final cloudUrl = remote ? MineruOcr.cloudUrl : null;
    final url = cloudUrl ?? _url;
    final token = cloudUrl == null ? _token : '';
    final chooseArea = !batch.pending && _scope == _Scope.area;
    Rect? area = batch.pending ? batch.area : null;
    setState(() => _starting = true);
    try {
      final provider = vision ? VisionOcr.configured() : null;
      if ((vision && provider == null) ||
          (remote &&
              (cloudUrl != null
                  ? !MineruOcr.cloudReady
                  : !MineruOcr.validConfig(url: url, token: token)))) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            content: vision
                ? const OcrModelTile()
                : Text(cloudUrl == null
                    ? l.pdfOcrConfigError
                    : MineruOcr.cloudChanged
                        ? l.cloudServicesChanged
                        : l.cloudServicesFailed),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx), child: Text(l.commonOk))
            ],
          ),
        );
        return;
      }
      final cloud =
          cloudUrl == null ? null : CloudServiceProfile.client('mineru');
      if (chooseArea) {
        final bytes = await session.render(widget.page);
        if (!mounted || !_active) return;
        final source = session.document.pages[widget.page - 1];
        area = await Navigator.push<Rect>(
            context,
            MaterialPageRoute(
                builder: (_) => PdfOcrArea(
                    image: bytes, aspectRatio: source.width / source.height)));
        if (area == null || !mounted || !_active) return;
        if (vision) {
          final png = await session.render(widget.page, area: area);
          if (mounted && _active) {
            await recognizePdfRegion(context, png, allowCopy: widget.allowCopy);
          }
          return;
        }
      }
      if (remote || provider != null) {
        final target = provider != null
            ? VisionOcr.destination(provider)
            : cloud != null
                ? '${l.cloudServicesTitle} · $url'
                : url;
        final info = vision
            ? l.pdfOcrAiConsent
            : area != null
                ? l.pdfOcrAreaConsent
                : pages.length == batch.totalPages
                    ? l.pdfOcrUploadAll
                    : l.pdfOcrUpload;
        final scope = await _startPreview(pages, area);
        if (!mounted ||
            !_active ||
            !await _confirm(l.pdfOcrAgree, '$target\n\n$scope\n\n$info') ||
            !mounted ||
            !_active) {
          return;
        }
      } else {
        final summary = await _startPreview(pages, area);
        if (!mounted ||
            !_active ||
            !await _confirm(l.pdfOcrStart, summary) ||
            !mounted ||
            !_active) {
          return;
        }
      }
      if (remote &&
          (cloud?.scope != CloudServiceProfile.scope('mineru') ||
              (cloud != null && !MineruOcr.cloudReady))) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(l.cloudServicesChanged)));
        }
        return;
      }
      await session.start(pages,
          remote: remote,
          url: url,
          token: token,
          cloud: cloud,
          vision: provider,
          area: area);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _starting = false);
    }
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
      if (!mounted || !_active) return;
      final source = session.document.pages[widget.page - 1];
      final edits = await Navigator.push<List<OcrLine>>(
          context,
          MaterialPageRoute(
            builder: (_) => _CorrectionPage(
              renderLine: (box) => session.render(widget.page, area: box),
              lines: result.lines,
              image: bytes,
              aspectRatio: source.width / source.height,
            ),
          ));
      if (edits == null || !mounted) return;
      await session.store
          .save(widget.page, edits, corrected: true, partial: result.partial);
      if (mounted) await _load();
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  String _preview(List<int> pages) {
    final l = L10n.of(context);
    return '${l.pdfOcrPages}  ${formatOcrPages(pages)}  ·  ${l.pdfOcrTotal}  ${pages.length}';
  }

  Future<String> _startPreview(List<int> pages, Rect? area) async {
    final l = L10n.of(context);
    final range = _preview(pages);
    final replace = (batch.pending ? batch.total : pages.length) == 1;
    var skipped = 0;
    for (final page in pages) {
      final cached = await session.store.read(page);
      if (!mounted || !_active) return '';
      if (skipOcrPage(cached, replace: replace)) skipped++;
    }
    final toProcess = pages.length - skipped;
    return '$range\n${l.pdfOcrBatchCounts(toProcess, skipped)}'
        '${area == null ? '' : '\n${l.pdfOcrAreaResult}'}';
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final pages = _pages;
    final result = _result;
    final single = pages?.length == 1 && pages?.first == widget.page;
    final isArea = batch.pending ? batch.area != null : _scope == _Scope.area;
    final error = TextStyle(color: theme.colorScheme.error);
    return SafeArea(
      child: Padding(
        padding:
            EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(children: [
                  Expanded(
                      child: Text(l.pdfOcrTitle,
                          style: theme.textTheme.titleLarge)),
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
                      Text(batch.vision
                          ? l.pdfOcrAi
                          : batch.remote
                              ? l.pdfOcrRemote
                              : l.pdfOcrLocal),
                    if (batch.running)
                      OutlinedButton(
                        onPressed: batch.pausing ? null : batch.pause,
                        child: Text(
                            batch.pausing ? l.pdfOcrPausing : l.commonPause),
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
                        if (result.partial) Text(l.pdfOcrAreaResult),
                        if (result.corrected) Text(l.pdfOcrCorrected),
                        if (result.lines.any((line) => line.box.isEmpty))
                          Text(l.pdfOcrNoBox, style: theme.textTheme.bodySmall),
                        if (result.lines.any((line) => !line.box.isEmpty))
                          Text(
                              result.lines.any((line) =>
                                      !line.box.isEmpty &&
                                      line.charBoxes.length !=
                                          line.text.runes.length)
                                  ? l.pdfOcrCoordinateEstimate
                                  : l.pdfOcrCoordinateExact,
                              style: theme.textTheme.bodySmall),
                        Wrap(spacing: 8, children: [
                          if (widget.allowCopy)
                            OutlinedButton.icon(
                              onPressed: () async {
                                await Clipboard.setData(ClipboardData(
                                    text: result.lines
                                        .map((line) => line.text)
                                        .join('\n')));
                              },
                              icon: const Icon(Icons.copy),
                              label: Text(l.pdfOcrCopyResult),
                            ),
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
                        for (final engine in OcrEngine.values)
                          ChoiceChip(
                            label: Text(switch (engine) {
                              OcrEngine.local => l.pdfOcrLocal,
                              OcrEngine.mineru => l.pdfOcrRemote,
                              OcrEngine.vision => l.pdfOcrAi,
                            }),
                            selected: engine == _engine,
                            onSelected: _starting
                                ? null
                                : (_) => setState(() => _engine = engine),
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
                              l.pdfOcrAll,
                              l.pdfOcrRegion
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
                      Text(_vision
                          ? l.pdfOcrAi
                          : _remote
                              ? l.pdfOcrRemote
                              : l.pdfOcrLocal),
                    if (_vision) const OcrModelTile(),
                    if (_remote)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(MineruOcr.cloudUrl ?? _url,
                            maxLines: 2, overflow: TextOverflow.ellipsis),
                        subtitle: Text(MineruOcr.cloudUrl == null
                            ? l.ocrSettingsTitle
                            : MineruOcr.cloudChanged
                                ? l.cloudServicesChanged
                                : MineruOcr.cloudReady
                                    ? l.cloudServicesTitle
                                    : l.cloudServicesFailed),
                        trailing: const Icon(Icons.settings_outlined),
                        onTap: () async {
                          await Navigator.push(
                              context,
                              MaterialPageRoute<void>(
                                builder: (_) => SettingsPageBody(
                                  title: l.ocrSettingsTitle,
                                  isMobile: true,
                                  sections: const OcrSettings(remoteOnly: true),
                                ),
                              ));
                          if (!mounted) return;
                          setState(() => _loading = true);
                          await _load(config: true, keepEngine: true);
                        },
                      ),
                    const SizedBox(height: 10),
                    if (pages != null)
                      Text(_preview(pages), style: theme.textTheme.titleSmall),
                    if (isArea) Text(l.pdfOcrAreaResult),
                    if (!_remote && !_vision)
                      Text(l.pdfOcrLocalInfo, style: theme.textTheme.bodySmall),
                    if (_vision || _remote)
                      Text(_vision && isArea
                          ? l.ocrRegionConfirm
                          : _vision
                              ? l.pdfOcrAiConsent
                              : isArea
                                  ? l.pdfOcrAreaConsent
                                  : pages?.length == batch.totalPages
                                      ? l.pdfOcrUploadAll
                                      : l.pdfOcrUpload),
                    if (!isArea)
                      Text(l.pdfOcrSkip, style: theme.textTheme.bodySmall),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: _starting ||
                              pages == null ||
                              (single &&
                                  !(isArea && _vision) &&
                                  result?.corrected == true &&
                                  !batch.pending)
                          ? null
                          : () => _start(pages),
                      child: Text(
                          !_remote && !_vision && !_installed
                              ? l.pdfOcrDownload
                              : batch.failed.isNotEmpty
                                  ? l.commonRetry
                                  : batch.pending
                                      ? l.pdfOcrResume
                                      : isArea
                                          ? l.pdfOcrRegion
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
            )),
      ),
    );
  }
}

class _CorrectionPage extends StatefulWidget {
  const _CorrectionPage(
      {required this.lines,
      required this.image,
      required this.aspectRatio,
      required this.renderLine});
  final Future<Uint8List> Function(Rect) renderLine;

  final List<OcrLine> lines;
  final Uint8List image;
  final double aspectRatio;

  @override
  State<_CorrectionPage> createState() => _CorrectionPageState();
}

class _CorrectionPageState extends State<_CorrectionPage> {
  late final _lines = List.of(widget.lines);
  VisionOcr? _vision;
  int? _checking;
  int _revision = 0;

  @override
  void dispose() {
    _vision?.dispose();
    super.dispose();
  }

  void _edit(int index, String text) {
    final original = widget.lines[index];
    _lines[index] = OcrLine(
      text: text,
      box: original.box,
      charBoxes: text.runes.length == original.text.runes.length
          ? original.charBoxes
          : const [],
    );
  }

  Widget _proofreadDiff(
      BuildContext context, String label, String before, String after) {
    final oldRunes = before.runes.toList();
    final newRunes = after.runes.toList();
    var prefix = 0;
    while (prefix < oldRunes.length &&
        prefix < newRunes.length &&
        oldRunes[prefix] == newRunes[prefix]) {
      prefix++;
    }
    var suffix = 0;
    while (suffix < oldRunes.length - prefix &&
        suffix < newRunes.length - prefix &&
        oldRunes[oldRunes.length - suffix - 1] ==
            newRunes[newRunes.length - suffix - 1]) {
      suffix++;
    }
    String changed(List<int> runes) => String.fromCharCodes(runes.sublist(
        prefix, suffix == 0 ? runes.length : runes.length - suffix));
    String commonStart(List<int> runes) =>
        String.fromCharCodes(runes.sublist(0, prefix));
    String commonEnd(List<int> runes) => suffix == 0
        ? ''
        : String.fromCharCodes(runes.sublist(runes.length - suffix));
    final style = Theme.of(context).textTheme.bodyMedium;
    final mark = style?.copyWith(
        backgroundColor: Theme.of(context).colorScheme.errorContainer);
    final added = style?.copyWith(
        backgroundColor: Theme.of(context).colorScheme.primaryContainer);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: Theme.of(context).textTheme.labelLarge),
      SelectableText.rich(TextSpan(style: style, children: [
        TextSpan(text: commonStart(oldRunes)),
        TextSpan(text: changed(oldRunes), style: mark),
        if (suffix > 0) TextSpan(text: commonEnd(oldRunes)),
      ])),
      SelectableText.rich(TextSpan(style: style, children: [
        TextSpan(text: commonStart(newRunes)),
        TextSpan(text: changed(newRunes), style: added),
        if (suffix > 0) TextSpan(text: commonEnd(newRunes)),
      ])),
    ]);
  }

  Future<void> _proof(int index, Rect box) async {
    final l = L10n.of(context);
    final provider = VisionOcr.configured();
    if (provider == null) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: const OcrModelTile(),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: Text(l.commonOk))
          ],
        ),
      );
      return;
    }
    final current = _lines[index].text;
    final allowed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
              title: Text(l.pdfOcrProof),
              scrollable: true,
              content: Text(
                  '${VisionOcr.destination(provider)}\n\n${l.pdfOcrProofConsent}'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(l.commonCancel)),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(l.pdfOcrAgree)),
              ],
            ));
    if (allowed != true || !mounted) return;
    setState(() => _checking = index);
    final client = VisionOcr(provider);
    _vision = client;
    try {
      final png = await widget.renderLine(box);
      if (!mounted) return;
      final suggestion = await client.proofread(png, current);
      if (!mounted) return;
      final accept = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
                title: Text(l.pdfOcrProof),
                scrollable: true,
                content: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(current),
                      const Divider(),
                      _proofreadDiff(
                          ctx, l.pdfOcrProofChanges, current, suggestion),
                    ]),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(l.commonCancel)),
                  if (current != suggestion)
                    FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: Text(l.pdfOcrAccept)),
                ],
              ));
      if (accept == true && mounted) {
        _edit(index, suggestion);
        _revision++;
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(l.pdfOcrError)));
      }
    } finally {
      client.dispose();
      _vision = null;
      if (mounted) setState(() => _checking = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(l.pdfOcrCompare),
        actions: [
          TextButton(
            onPressed:
                _checking == null ? () => Navigator.pop(context, _lines) : null,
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
                key: ValueKey('$index-$_revision'),
                readOnly: _checking == index,
                initialValue: _lines[index].text,
                maxLines: null,
                decoration: InputDecoration(
                    labelText: '${l.pdfOcrLine} ${index + 1}',
                    suffixIcon: original.box.isEmpty || box.isEmpty
                        ? null
                        : IconButton(
                            tooltip: l.pdfOcrProof,
                            onPressed: _checking == null
                                ? () => _proof(index, box)
                                : null,
                            icon: _checking == index
                                ? const SizedBox.square(
                                    dimension: 20,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2))
                                : const Icon(Icons.auto_fix_high_outlined),
                          )),
                onChanged: (text) => _edit(index, text),
              ),
            ]),
          );
        },
      ),
    );
  }
}
