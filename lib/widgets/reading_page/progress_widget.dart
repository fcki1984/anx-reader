import 'dart:async';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';

class ReaderProgressBar extends StatefulWidget {
  const ReaderProgressBar({
    super.key,
    required this.chapter,
    required this.progress,
    required this.onPrevious,
    required this.onNext,
    required this.onSeek,
    this.pages,
    this.fixedLayout = false,
  });

  final String chapter;
  final double progress;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final bool fixedLayout;
  final FutureOr<void> Function(double) onSeek;
  final (int, int)? pages;

  @override
  State<ReaderProgressBar> createState() => _ReaderProgressBarState();
}

class _ReaderProgressBarState extends State<ReaderProgressBar> {
  double? _drag;
  int _revision = 0;

  Future<void> _seek(double value) async {
    final revision = ++_revision;
    setState(() => _drag = value);
    try {
      await widget.onSeek(value);
    } catch (_) {
      if (mounted && revision == _revision) {
        final l = L10n.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${l.readerProgress} · ${l.commonFailed}')),
        );
      }
    } finally {
      if (mounted && revision == _revision) setState(() => _drag = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final value = _drag ?? widget.progress.clamp(0.0, 1.0);
    final percent = (value * 100).toStringAsFixed(1);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Row(children: [
          Expanded(
              child: Text(widget.chapter,
                  style: Theme.of(context).textTheme.bodyLarge,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis)),
          const SizedBox(width: 8),
          Text('$percent%',
              style: Theme.of(context)
                  .textTheme
                  .labelLarge
                  ?.copyWith(color: Theme.of(context).colorScheme.primary)),
        ]),
        Row(children: [
          if (widget.onPrevious != null)
            IconButton(
                tooltip: l.readerPreviousChapter,
                icon: const Icon(Icons.skip_previous_outlined),
                onPressed: widget.onPrevious),
          Expanded(
              child: Slider(
                  value: value,
                  onChangeStart: (_) => _revision++,
                  onChanged: (v) => setState(() => _drag = v),
                  onChangeEnd: _seek)),
          if (widget.onNext != null)
            IconButton(
                tooltip: l.readerNextChapter,
                icon: const Icon(Icons.skip_next_outlined),
                onPressed: widget.onNext),
        ]),
        if (widget.fixedLayout)
          Text(l.readerFixedZoom, style: Theme.of(context).textTheme.bodySmall)
        else if (widget.pages case (int page, int count)
            when count > 0 && page > 0) ...[
          Text(l.readerLayoutPages,
              style: Theme.of(context).textTheme.bodySmall),
          Row(children: [
            ProgressDisplay(
                mainText: '$page', subText: l.readingPageCurrentPage),
            ProgressDisplay(
                mainText: '$count', subText: l.readingPageChapterPages),
          ]),
        ],
      ]),
    );
  }
}

class ProgressDisplay extends StatelessWidget {
  const ProgressDisplay({
    super.key,
    required this.mainText,
    required this.subText,
  });

  final String mainText;
  final String subText;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        children: [
          Text(
            mainText,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleLarge,
          ),
          Text(
            subText,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          )
        ],
      ),
    );
  }
}
