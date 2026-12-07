import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/tts_factory.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/widgets/reading_page/progress_widget.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:iconsx_plus/iconsx_plus.dart';

class PdfProgressPanel extends StatefulWidget {
  const PdfProgressPanel({
    super.key,
    required this.currentPage,
    required this.totalPages,
    required this.chapterTitle,
    required this.isDocumentReady,
    required this.onGoToPage,
    required this.onPrevChapter,
    required this.onNextChapter,
    required this.onOpenThumbnails,
  });

  final int currentPage;
  final int totalPages;
  final String chapterTitle;
  final bool isDocumentReady;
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

  @override
  void initState() {
    super.initState();
    _sliderPage = widget.currentPage.toDouble();
  }

  @override
  void didUpdateWidget(covariant PdfProgressPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.currentPage != widget.currentPage &&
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
    final controller = TextEditingController(text: '${widget.currentPage}');
    final result = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${L10n.of(ctx).readingPageCurrentPage} (1-${widget.totalPages})'),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          onSubmitted: (val) {
            final parsed = int.tryParse(val.trim());
            Navigator.pop(ctx, parsed);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(L10n.of(ctx).commonCancel),
          ),
          TextButton(
            onPressed: () {
              final parsed = int.tryParse(controller.text.trim());
              Navigator.pop(ctx, parsed);
            },
            child: Text(L10n.of(ctx).commonOk),
          ),
        ],
      ),
    );
    controller.dispose();
    if (result != null) {
      final clamped = result.clamp(1, widget.totalPages);
      setState(() => _sliderPage = clamped.toDouble());
      await widget.onGoToPage(clamped);
    }
  }

  @override
  Widget build(BuildContext context) {
    final safeTotal = widget.totalPages > 0 ? widget.totalPages : 1;
    final clampedPage = _sliderPage.clamp(1.0, safeTotal.toDouble());
    final percentage =
        widget.totalPages > 0 ? (clampedPage / widget.totalPages) * 100.0 : 0.0;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16.0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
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
          Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: widget.isDocumentReady ? widget.onPrevChapter : null,
              ),
              Expanded(
                child: Slider(
                  min: 1.0,
                  max: safeTotal > 1 ? safeTotal.toDouble() : 2.0,
                  value: safeTotal > 1 ? clampedPage : 1.0,
                  onChanged: (!widget.isDocumentReady || safeTotal <= 1)
                      ? null
                      : (value) {
                          setState(() => _sliderPage = value);
                          _debounce?.cancel();
                          _debounce = Timer(
                            const Duration(milliseconds: 80),
                            () => widget.onGoToPage(value.round()),
                          );
                        },
                ),
              ),
              IconButton(
                icon: const Icon(Icons.arrow_forward),
                onPressed: widget.isDocumentReady ? widget.onNextChapter : null,
              ),
            ],
          ),
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: widget.isDocumentReady
                ? () => _showJumpToPageDialog(context)
                : null,
            child: Padding(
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
                  IconButton(
                    tooltip: L10n.of(context).pdfThumbnails,
                    icon: const Icon(Icons.grid_view_outlined),
                    onPressed: widget.isDocumentReady
                        ? widget.onOpenThumbnails
                        : null,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
        ],
      ),
    );
  }
}

class PdfStylePanel extends StatelessWidget {
  const PdfStylePanel({
    super.key,
    required this.config,
    required this.currentZoom,
    required this.isDocumentReady,
    required this.onConfigChanged,
    required this.onZoomIn,
    required this.onZoomOut,
    required this.onResetZoom,
    required this.onOpenReflow,
  });

  final PdfConfig config;
  final double currentZoom;
  final bool isDocumentReady;
  final ValueChanged<PdfConfig> onConfigChanged;
  final VoidCallback onZoomIn;
  final VoidCallback onZoomOut;
  final VoidCallback onResetZoom;
  final VoidCallback onOpenReflow;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);

    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Zoom controls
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
                child: Text('${(currentZoom * 100).round()}%'),
              ),
              IconButton(
                icon: const Icon(Icons.add_circle_outline),
                onPressed: isDocumentReady ? onZoomIn : null,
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
          if (config.viewMode == PdfViewMode.facingPages)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l10n.pdfShowCoverAlone),
              value: config.coverPageSeparate,
              onChanged: (v) =>
                  onConfigChanged(config.copyWith(coverPageSeparate: v)),
            ),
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
          // Margin cropping (Auto / Manual)
          Row(
            children: [
              Text(
                l10n.pdfMarginCrop,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const Spacer(),
              TextButton.icon(
                icon: const Icon(Icons.article_outlined, size: 18),
                label: Text(l10n.pdfReflowMode),
                onPressed: isDocumentReady ? onOpenReflow : null,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ChoiceChip(
                label: Text(l10n.pdfMarginCropOff),
                selected: config.marginCropMode == PdfMarginCropMode.off,
                onSelected: (_) => onConfigChanged(
                  config.copyWith(marginCropMode: PdfMarginCropMode.off),
                ),
              ),
              ChoiceChip(
                label: Text(l10n.pdfMarginCropAuto),
                selected: config.marginCropMode == PdfMarginCropMode.auto,
                onSelected: (_) => onConfigChanged(
                  config.copyWith(marginCropMode: PdfMarginCropMode.auto),
                ),
              ),
              ChoiceChip(
                label: Text(l10n.pdfMarginCropManual),
                selected: config.marginCropMode == PdfMarginCropMode.manual,
                onSelected: (_) => onConfigChanged(
                  config.copyWith(marginCropMode: PdfMarginCropMode.manual),
                ),
              ),
            ],
          ),
          if (config.marginCropMode == PdfMarginCropMode.manual) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Text(
                  '${(config.manualCropPercent * 100).round()}%',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                Expanded(
                  child: Slider(
                    min: 0.0,
                    max: 0.22,
                    divisions: 11,
                    value: config.manualCropPercent.clamp(0.0, 0.22),
                    onChanged: (v) => onConfigChanged(
                      config.copyWith(manualCropPercent: v),
                    ),
                  ),
                ),
              ],
            ),
          ],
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
    final tts = TtsFactory().current;
    return ValueListenableBuilder<TtsStateEnum>(
      valueListenable: tts.ttsStateNotifier,
      builder: (context, ttsState, _) {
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
                      min: 0.2,
                      max: 2.0,
                      divisions: 18,
                      label: '${Prefs().ttsRate.toStringAsFixed(1)}x',
                      value: Prefs().ttsRate.clamp(0.2, 2.0),
                      onChanged: (v) {
                        setState(() {
                          Prefs().ttsRate = v;
                          tts.rate = v;
                        });
                      },
                    ),
                  ),
                  Text('${Prefs().ttsRate.toStringAsFixed(1)}x'),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
