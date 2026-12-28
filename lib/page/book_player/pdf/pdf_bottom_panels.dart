import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_navigation.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reflow_view.dart';
import 'package:anx_reader/service/pdf/pdf_margin_cropper.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/widgets/reading_page/progress_widget.dart';
import 'package:flutter/material.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:pdfrx/pdfrx.dart';

class PdfProgressPanel extends StatefulWidget {
  const PdfProgressPanel({
    super.key,
    required this.currentPage,
    required this.totalPages,
    required this.chapterTitle,
    required this.isDocumentReady,
    this.document,
    required this.onGoToPage,
    required this.onPrevChapter,
    required this.onNextChapter,
    required this.onOpenThumbnails,
  });

  final int currentPage;
  final int totalPages;
  final String chapterTitle;
  final bool isDocumentReady;
  final PdfDocument? document;
  final Future<void> Function(int page) onGoToPage;
  final VoidCallback onPrevChapter;
  final VoidCallback onNextChapter;
  final VoidCallback onOpenThumbnails;

  @override
  State<PdfProgressPanel> createState() => _PdfProgressPanelState();
}

class _PdfProgressPanelState extends State<PdfProgressPanel> {
  Timer? _debounce;
  late double _sliderPage;
  bool _isScrubbing = false;

  @override
  void initState() {
    super.initState();
    _sliderPage = widget.currentPage.toDouble();
  }

  @override
  void didUpdateWidget(covariant PdfProgressPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.currentPage != widget.currentPage &&
        !_isScrubbing &&
        (_debounce == null || !_debounce!.isActive)) {
      _sliderPage = widget.currentPage.toDouble();
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  Future<void> _showJumpToPageDialog(BuildContext context) async {
    if (!widget.isDocumentReady || widget.totalPages <= 0) return;
    final clamped = await showPdfJumpToPageDialog(
      context,
      currentPage: widget.currentPage,
      totalPages: widget.totalPages,
    );
    if (clamped != null && mounted) {
      setState(() => _sliderPage = clamped.toDouble());
      await widget.onGoToPage(clamped);
    }
  }

  @override
  Widget build(BuildContext context) {
    final safeTotal = widget.totalPages > 0 ? widget.totalPages : 1;
    final clampedPage = _sliderPage.clamp(1.0, safeTotal.toDouble());
    final previewPage = clampedPage.round().clamp(1, safeTotal);
    final percentage =
        widget.totalPages > 0 ? (clampedPage / widget.totalPages) * 100.0 : 0.0;
    final doc = widget.document;

    return LayoutBuilder(builder: (context, constraints) {
      final textSize = MediaQuery.textScalerOf(context).scale(18);
      final compact = constraints.maxHeight < 96 + 4 * textSize ||
          constraints.maxWidth < 16 * textSize;
      final thumbnails = IconButton(
        tooltip: L10n.of(context).pdfThumbnails,
        icon: const Icon(Icons.grid_view_outlined),
        onPressed: widget.isDocumentReady ? widget.onOpenThumbnails : null,
      );
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16.0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Lay out controls first. Only the space left above them may be
            // used by a preview, even when the sheet has a short height cap.
            if (_isScrubbing && doc != null && widget.totalPages > 0)
              Flexible(child: LayoutBuilder(builder: (_, space) {
                if (space.maxHeight < 56) return const SizedBox.shrink();
                return FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Container(
                          padding: const EdgeInsets.all(6),
                          decoration: BoxDecoration(
                            color: Theme.of(context)
                                .colorScheme
                                .surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(10),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.14),
                                blurRadius: 8,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: SizedBox(
                                  width: 66,
                                  height: 88,
                                  child: PdfPageView(
                                    document: doc,
                                    pageNumber: previewPage,
                                    maximumDpi: 72,
                                    alignment: Alignment.center,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '$previewPage / ${widget.totalPages}',
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleSmall
                                        ?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${percentage.toStringAsFixed(1)}%',
                                    style:
                                        Theme.of(context).textTheme.bodySmall,
                                  ),
                                ],
                              ),
                              const SizedBox(width: 6),
                            ],
                          ),
                        )));
              })),
            if (!compact) ...[
              const SizedBox(height: 10),
              Text(
                widget.chapterTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 18,
                  fontFamily: 'SourceHanSerif',
                  fontWeight: FontWeight.bold,
                ),
              ),
              const Divider(),
            ],
            Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed:
                      widget.isDocumentReady ? widget.onPrevChapter : null,
                ),
                Expanded(
                  child: Slider(
                    min: 1.0,
                    max: safeTotal > 1 ? safeTotal.toDouble() : 2.0,
                    value: safeTotal > 1 ? clampedPage : 1.0,
                    onChangeStart: (!widget.isDocumentReady || safeTotal <= 1)
                        ? null
                        : (_) => setState(() => _isScrubbing = true),
                    onChanged: (!widget.isDocumentReady || safeTotal <= 1)
                        ? null
                        : (value) {
                            setState(() => _sliderPage = value);
                            _debounce?.cancel();
                            _debounce = Timer(
                              const Duration(milliseconds: 90),
                              () => widget.onGoToPage(value.round()),
                            );
                          },
                    onChangeEnd: (!widget.isDocumentReady || safeTotal <= 1)
                        ? null
                        : (value) {
                            _debounce?.cancel();
                            setState(() {
                              _sliderPage = value;
                              _isScrubbing = false;
                            });
                            unawaited(widget.onGoToPage(value.round()));
                          },
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.arrow_forward),
                  onPressed:
                      widget.isDocumentReady ? widget.onNextChapter : null,
                ),
              ],
            ),
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: widget.isDocumentReady
                  ? () => _showJumpToPageDialog(context)
                  : null,
              child: compact
                  ? Row(children: [
                      Expanded(
                          child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                  '$previewPage / ${widget.totalPages}   ${percentage.toStringAsFixed(1)}%',
                                  style: Theme.of(context)
                                      .textTheme
                                      .titleMedium))),
                      thumbnails,
                    ])
                  : Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        children: [
                          ProgressDisplay(
                            mainText: '${clampedPage.round()}',
                            subText: L10n.of(context).readingPageCurrentPage,
                          ),
                          ProgressDisplay(
                            mainText: '${widget.totalPages}',
                            subText: L10n.of(context).readingPageChapterPages,
                          ),
                          ProgressDisplay(
                            mainText: percentage.toStringAsFixed(1),
                            subText: '%',
                          ),
                          thumbnails,
                        ],
                      ),
                    ),
            ),
            if (!compact) const SizedBox(height: 10),
          ],
        ),
      );
    });
  }
}

class PdfStylePanel extends StatelessWidget {
  const PdfStylePanel({
    super.key,
    required this.config,
    this.document,
    this.currentPage = 1,
    this.cropCache,
    required this.currentZoom,
    required this.isDocumentReady,
    required this.hasCustomBookConfig,
    required this.onConfigChanged,
    required this.onSaveAsGlobalDefault,
    required this.onResetToGlobalDefault,
    required this.onZoomIn,
    required this.onZoomOut,
    required this.onResetZoom,
    required this.onOpenReflow,
  });

  final PdfConfig config;
  final PdfDocument? document;
  final int currentPage;
  final PdfOddEvenCropCache? cropCache;
  final double currentZoom;
  final bool isDocumentReady;
  final bool hasCustomBookConfig;
  final ValueChanged<PdfConfig> onConfigChanged;
  final VoidCallback onSaveAsGlobalDefault;
  final VoidCallback onResetToGlobalDefault;
  final VoidCallback onZoomIn;
  final VoidCallback onZoomOut;
  final VoidCallback onResetZoom;
  final VoidCallback onOpenReflow;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final rotationDegrees = config.rotationQuarterTurns * 90;

    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Zoom & Rotation controls
          Row(
            children: [
              Text(
                l10n.pdfZoom,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.remove_circle_outline),
                onPressed: isDocumentReady ? onZoomOut : null,
              ),
              TextButton(
                onPressed: isDocumentReady ? onResetZoom : null,
                child: Text(PdfZoomHelper.formatZoomPercent(currentZoom)),
              ),
              IconButton(
                icon: const Icon(Icons.add_circle_outline),
                onPressed: isDocumentReady ? onZoomIn : null,
              ),
              const SizedBox(width: 4),
              ActionChip(
                avatar: const Icon(Icons.rotate_right, size: 16),
                label: Text('$rotationDegrees°'),
                tooltip: l10n.pdfRotatePage,
                onPressed: isDocumentReady
                    ? () => onConfigChanged(
                          config.copyWith(
                            rotationQuarterTurns:
                                (config.rotationQuarterTurns + 1) % 4,
                          ),
                        )
                    : null,
              ),
            ],
          ),
          const Divider(height: 16),
          // Layout mode
          Text(
            l10n.pageTurningStyle,
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ChoiceChip(
                label: Text(l10n.scroll),
                selected: config.viewMode == PdfViewMode.verticalScroll,
                onSelected: (_) => onConfigChanged(
                  config.copyWith(viewMode: PdfViewMode.verticalScroll),
                ),
              ),
              ChoiceChip(
                label: Text(l10n.slide),
                selected: config.viewMode == PdfViewMode.horizontalScroll,
                onSelected: (_) => onConfigChanged(
                  config.copyWith(viewMode: PdfViewMode.horizontalScroll),
                ),
              ),
              ChoiceChip(
                label: Text(l10n.readingPageDouble),
                selected: config.viewMode == PdfViewMode.facingPages,
                onSelected: (_) => onConfigChanged(
                  config.copyWith(viewMode: PdfViewMode.facingPages),
                ),
              ),
            ],
          ),
          if (config.viewMode == PdfViewMode.verticalScroll)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l10n.pdfHorizontalScrollLock),
              value: config.horizontalScrollLock,
              onChanged: (v) =>
                  onConfigChanged(config.copyWith(horizontalScrollLock: v)),
            ),
          if (config.viewMode == PdfViewMode.facingPages) ...[
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l10n.pdfShowCoverAlone),
              value: config.coverPageSeparate,
              onChanged: (v) =>
                  onConfigChanged(config.copyWith(coverPageSeparate: v)),
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Text(
                  l10n.pdfReadingDirection,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const Spacer(),
                ChoiceChip(
                  label: Text(l10n.pdfDirectionLtr),
                  selected: config.readingDirection == PdfReadingDirection.ltr,
                  onSelected: (_) => onConfigChanged(
                    config.copyWith(
                      readingDirection: PdfReadingDirection.ltr,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: Text(l10n.pdfDirectionRtl),
                  selected: config.readingDirection == PdfReadingDirection.rtl,
                  onSelected: (_) => onConfigChanged(
                    config.copyWith(
                      readingDirection: PdfReadingDirection.rtl,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const Divider(height: 16),
          // Color filter mode (pageImageColorFilter)
          Text(
            l10n.readingPageTheme,
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ChoiceChip(
                label: Text(l10n.readingPageOriginal),
                selected: config.colorMode == PdfColorMode.original,
                onSelected: (_) => onConfigChanged(
                  config.copyWith(colorMode: PdfColorMode.original),
                ),
              ),
              ChoiceChip(
                label: Text(l10n.settingsDarkMode),
                selected: config.colorMode == PdfColorMode.darkInvert,
                onSelected: (_) => onConfigChanged(
                  config.copyWith(colorMode: PdfColorMode.darkInvert),
                ),
              ),
              ChoiceChip(
                label: Text(l10n.pdfColorSepia),
                selected: config.colorMode == PdfColorMode.sepia,
                onSelected: (_) => onConfigChanged(
                  config.copyWith(colorMode: PdfColorMode.sepia),
                ),
              ),
              ChoiceChip(
                label: Text(l10n.settingsAppearanceTheme),
                selected: config.colorMode == PdfColorMode.followTheme,
                onSelected: (_) => onConfigChanged(
                  config.copyWith(colorMode: PdfColorMode.followTheme),
                ),
              ),
            ],
          ),
          if (config.colorMode == PdfColorMode.darkInvert) ...[
            const SizedBox(height: 8),
            Text(
              l10n.pdfDarkInvertNotice,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
          ],
          const Divider(height: 16),
          PdfPageLayoutControls(
            config: config,
            document: isDocumentReady ? document : null,
            currentPage: currentPage,
            cropCache: cropCache,
            onConfigChanged: onConfigChanged,
            onOpenReflow: isDocumentReady ? onOpenReflow : null,
          ),
          const Divider(height: 16),
          // Per-book preference scope controls
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                l10n.pdfConfigScopePerBook,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
              TextButton(
                onPressed: onSaveAsGlobalDefault,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                child: Text(l10n.pdfConfigSaveAsGlobal),
              ),
              if (hasCustomBookConfig)
                TextButton(
                  onPressed: onResetToGlobalDefault,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  child: Text(l10n.pdfConfigResetToGlobal),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class PdfTtsPanel extends StatefulWidget {
  const PdfTtsPanel({
    super.key,
    required this.isDocumentReady,
    required this.onStartTts,
    required this.onPrevSentence,
    required this.onNextSentence,
    required this.onPrevPage,
    required this.onNextPage,
  });

  final bool isDocumentReady;
  final Future<void> Function() onStartTts;
  final Future<void> Function() onPrevSentence;
  final Future<void> Function() onNextSentence;
  final Future<void> Function() onPrevPage;
  final Future<void> Function() onNextPage;

  @override
  State<PdfTtsPanel> createState() => _PdfTtsPanelState();
}

class _PdfTtsPanelState extends State<PdfTtsPanel> {
  final TtsHandler _ttsHandler = TtsHandler();

  @override
  Widget build(BuildContext context) {
    final playback = _ttsHandler.ttsStateNotifier;
    return ListenableBuilder(
      listenable: Listenable.merge([playback, Prefs(), CloudServiceProfile.changes]),
      builder: (context, _) {
        final ttsState = playback.value;
        final isPlaying = ttsState == TtsStateEnum.playing;
        final isPaused = ttsState == TtsStateEnum.paused;

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  IconButton(
                    icon: const Icon(Icons.skip_previous),
                    onPressed: widget.isDocumentReady
                        ? () => widget.onPrevPage()
                        : null,
                  ),
                  IconButton(
                    icon: const Icon(Icons.fast_rewind),
                    onPressed: (isPlaying || isPaused)
                        ? () => widget.onPrevSentence()
                        : null,
                  ),
                  IconButton(
                    iconSize: 36,
                    icon: Icon(
                      isPlaying ? EvaIcons.pause_circle : EvaIcons.play_circle,
                    ),
                    onPressed: !widget.isDocumentReady
                        ? null
                        : () async {
                            if (isPlaying) {
                              await _ttsHandler.pause();
                            } else if (isPaused) {
                              await _ttsHandler.play();
                            } else {
                              await widget.onStartTts();
                            }
                          },
                  ),
                  IconButton(
                    icon: const Icon(Icons.fast_forward),
                    onPressed: (isPlaying || isPaused)
                        ? () => widget.onNextSentence()
                        : null,
                  ),
                  IconButton(
                    icon: const Icon(Icons.skip_next),
                    onPressed: widget.isDocumentReady
                        ? () => widget.onNextPage()
                        : null,
                  ),
                  IconButton(
                    icon: const Icon(Icons.stop_circle_outlined),
                    onPressed: (isPlaying || isPaused)
                        ? () => _ttsHandler.stop()
                        : null,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  const Icon(Icons.speed, size: 18),
                  Expanded(
                    child: Slider(
                      min: _ttsHandler.minimumRate.clamp(0.2, 2.0),
                      max: 2.0,
                      divisions: _ttsHandler.minimumRate == 0.25
                          ? 35
                          : ((2 - _ttsHandler.minimumRate.clamp(0.2, 2.0)) * 10)
                              .round(),
                      label: '${_ttsHandler.rate.toStringAsFixed(2)}x',
                      value: _ttsHandler.rate.clamp(0.2, 2.0),
                      onChanged: !_ttsHandler.supportsRate
                          ? null
                          : (v) {
                              setState(() {
                                _ttsHandler.rate = v;
                              });
                            },
                    ),
                  ),
                  if (_ttsHandler.supportsRate)
                    Text('${_ttsHandler.rate.toStringAsFixed(2)}x'),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Page framing and text order affect only the current book unless the reader
/// explicitly uses the existing “save as default” control.
class PdfPageLayoutControls extends StatelessWidget {
  const PdfPageLayoutControls({
    super.key,
    required this.config,
    this.document,
    this.currentPage = 1,
    this.cropCache,
    required this.onConfigChanged,
    required this.onOpenReflow,
  });

  final PdfConfig config;
  final PdfDocument? document;
  final int currentPage;
  final PdfOddEvenCropCache? cropCache;
  final ValueChanged<PdfConfig> onConfigChanged;
  final VoidCallback? onOpenReflow;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final title = theme.textTheme.titleSmall;
    final hint = theme.textTheme.bodySmall
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final spread = config.viewMode == PdfViewMode.facingPages;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(l.pdfMarginCrop, style: title),
      const SizedBox(height: 6),
      if (!spread) ...[
        Wrap(spacing: 8, runSpacing: 4, children: [
          for (final mode in PdfMarginCropMode.values)
            ChoiceChip(
              label: Text([
                l.pdfMarginCropOff,
                l.pdfMarginCropAuto,
                l.pdfMarginCropManual
              ][mode.index]),
              selected: config.marginCropMode == mode,
              onSelected: (_) =>
                  onConfigChanged(config.copyWith(marginCropMode: mode)),
            ),
        ]),
        if (config.marginCropMode == PdfMarginCropMode.auto)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(l.pdfOddEvenCrop),
            value: config.useOddEvenCrop,
            onChanged: (v) =>
                onConfigChanged(config.copyWith(useOddEvenCrop: v)),
          ),
        if (config.marginCropMode == PdfMarginCropMode.manual)
          for (final left in [true, false])
            _margin(
                left ? l.pdfCropLeft : l.pdfCropRight,
                left ? config.manualCropPercent : config.rightCropPercent,
                (v) => onConfigChanged(left
                    ? config.copyWith(manualCropPercent: v)
                    : config.copyWith(rightCropPercent: v))),
      ],
      if (document != null &&
          document!.pages.isNotEmpty &&
          (spread || config.marginCropMode != PdfMarginCropMode.off))
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: PdfFacingSpreadCropPreview(
            document: document!,
            currentPage: currentPage,
            config: config,
            cropCache: cropCache,
          ),
        ),
      Text(spread ? l.pdfCropSpread : l.pdfCropHint, style: hint),
      const Divider(height: 24),
      Row(children: [
        Expanded(child: Text(l.pdfColumnOrder, style: title)),
        Flexible(
            child: TextButton.icon(
          icon: const Icon(Icons.article_outlined, size: 18),
          label: Text(l.pdfReflowMode),
          onPressed: onOpenReflow,
        )),
      ]),
      for (final pair in const [
        [PdfColumnOrder.auto, PdfColumnOrder.original],
        [PdfColumnOrder.leftFirst, PdfColumnOrder.rightFirst],
      ])
        Wrap(spacing: 8, runSpacing: 4, children: [
          for (final order in pair)
            ChoiceChip(
              label: Text(columnOrderLabel(l, order)),
              selected: config.columnOrder == order,
              onSelected: (_) =>
                  onConfigChanged(config.copyWith(columnOrder: order)),
            ),
        ]),
      const SizedBox(height: 6),
      Text(l.pdfColumnHint, style: hint),
    ]);
  }

  Widget _margin(String label, double percent, ValueChanged<double> change) =>
      Row(children: [
        Text(label),
        Expanded(
            child: Slider(
          min: 0,
          max: .22,
          divisions: 22,
          value: percent.clamp(0, .22),
          onChanged: change,
        )),
        SizedBox(
            width: 46,
            child:
                Text('${(percent * 100).round()}%', textAlign: TextAlign.end)),
      ]);
}

/// Render actual pages. Looking ahead must not change the reader's crop
/// cache or move its reading position.
class PdfFacingSpreadCropPreview extends StatelessWidget {
  const PdfFacingSpreadCropPreview({
    super.key,
    required this.document,
    required this.currentPage,
    required this.config,
    this.cropCache,
  });

  final PdfDocument document;
  final int currentPage;
  final PdfConfig config;
  final PdfOddEvenCropCache? cropCache;

  static List<int> pages(int page, int count, {required bool cover}) {
    if (count < 2) return count < 1 ? const [] : const [1];
    final first = (page - (page.isOdd == cover ? 1 : 0)).clamp(1, count - 1);
    return [first, first + 1];
  }

  @override
  Widget build(BuildContext context) {
    final spread = config.viewMode == PdfViewMode.facingPages;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Directionality(
        textDirection: config.readingDirection == PdfReadingDirection.rtl
            ? TextDirection.rtl
            : TextDirection.ltr,
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          for (final number in pages(currentPage, document.pages.length,
              cover: config.coverPageSeparate))
            Flexible(
                child: Column(children: [
              SizedBox(
                  height: 126,
                  child: _CropPage(
                    key: ObjectKey(document.pages[number - 1]),
                    document: document,
                    number: number,
                    cache: cropCache,
                    mode:
                        spread ? PdfMarginCropMode.off : config.marginCropMode,
                    config: config,
                  )),
              Text('$number', style: Theme.of(context).textTheme.labelSmall),
            ])),
        ]),
      ),
      if (!spread)
        Text(L10n.of(context).pdfCropSpreadPreview,
            style: Theme.of(context).textTheme.bodySmall),
    ]);
  }
}

class _CropPage extends StatefulWidget {
  const _CropPage(
      {super.key,
      required this.document,
      required this.number,
      required this.cache,
      required this.mode,
      required this.config});
  final PdfDocument document;
  final int number;
  final PdfOddEvenCropCache? cache;
  final PdfMarginCropMode mode;
  final PdfConfig config;

  @override
  State<_CropPage> createState() => _CropPageState();
}

class _CropPageState extends State<_CropPage> {
  late final Future<Rect> _bounds = _probe();

  Future<Rect> _probe() async {
    final known = widget.cache?.boundsForPage(widget.number, useOddEven: false);
    if (known != null) return known;
    final page = await widget.document.pages[widget.number - 1].ensureLoaded();
    if (!mounted) return Rect.zero;
    return PdfMarginCropper.probePageContentBounds(page);
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    if (widget.mode == PdfMarginCropMode.off) return _preview(context, null);
    if (widget.mode == PdfMarginCropMode.manual) {
      return _preview(
          context,
          PdfMarginCropper.computeManualCropTransform(config.manualCropPercent,
              rightMargin: config.rightCropPercent));
    }
    return FutureBuilder<Rect>(
        future: _bounds,
        builder: (context, state) {
          final exact = state.data;
          if (exact == null) return _preview(context, null);
          final shared = config.useOddEvenCrop
              ? widget.cache?.boundsForPage(widget.number, useOddEven: true)
              : null;
          return _preview(
              context,
              PdfMarginCropper.computeAutoCropTransform(shared == null
                  ? exact
                  : PdfMarginCropper.unionBounds(shared, exact)));
        });
  }

  Widget _preview(BuildContext context, PdfCropTransform? crop) {
    final color = Theme.of(context).colorScheme.error.withValues(alpha: .36);
    return PdfPageView(
        document: widget.document,
        pageNumber: widget.number,
        maximumDpi: 72,
        decorationBuilder: (_, size, page, image) {
          final half = crop == null ? .5 : .5 / crop.zoomFactor;
          final center = crop?.centerXRatio ?? .5;
          return Center(
              child: AspectRatio(
            aspectRatio: size.aspectRatio,
            child: Stack(fit: StackFit.expand, children: [
              if (image != null) image,
              for (final edge in [
                (Alignment.centerLeft, center - half),
                (Alignment.centerRight, 1 - center - half)
              ])
                if (image != null && edge.$2 > .0001)
                  FractionallySizedBox(
                      alignment: edge.$1,
                      widthFactor: edge.$2,
                      child: ColoredBox(color: color)),
            ]),
          ));
        });
  }
}
