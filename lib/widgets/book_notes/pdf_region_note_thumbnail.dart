import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/service/pdf/pdf_region_thumbnail_service.dart';
import 'package:flutter/material.dart';

/// Displays a lazily rendered, disk-cached cropped JPEG thumbnail for a
/// scanned-PDF area highlight note (`pdf-rect:v1:...`) inside note cards.
class PdfRegionNoteThumbnail extends StatefulWidget {
  const PdfRegionNoteThumbnail({
    super.key,
    required this.book,
    required this.region,
    required this.accentColor,
  });

  final Book book;
  final PdfRegionAnchor region;
  final Color accentColor;

  @override
  State<PdfRegionNoteThumbnail> createState() => _PdfRegionNoteThumbnailState();
}

class _PdfRegionNoteThumbnailState extends State<PdfRegionNoteThumbnail> {
  File? _file;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant PdfRegionNoteThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.book.id != widget.book.id ||
        oldWidget.region != widget.region) {
      _file = null;
      _loading = true;
      _load();
    }
  }

  Future<void> _load() async {
    final file = await PdfRegionThumbnailService.getOrRenderThumbnail(
      book: widget.book,
      region: widget.region,
    );
    if (!mounted) return;
    setState(() {
      _file = file;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return Container(
        margin: const EdgeInsets.only(top: 6, bottom: 6),
        height: 72,
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }

    final file = _file;
    if (file == null) {
      return const SizedBox.shrink();
    }

    return Container(
      margin: const EdgeInsets.only(top: 6, bottom: 6),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: widget.accentColor.withValues(alpha: 0.7),
          width: 1.4,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxHeight: 150,
          minHeight: 40,
        ),
        child: Image.file(
          file,
          fit: BoxFit.contain,
          errorBuilder: (_, __, ___) => const SizedBox.shrink(),
        ),
      ),
    );
  }
}
