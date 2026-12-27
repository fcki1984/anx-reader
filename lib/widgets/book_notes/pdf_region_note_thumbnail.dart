import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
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
    this.compact = false,
  });

  final Book book;
  final PdfRegionAnchor region;
  final Color accentColor;
  final bool compact;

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
    final book = widget.book;
    final region = widget.region;
    final file = await PdfRegionThumbnailService.getOrRenderThumbnail(
      book: book,
      region: region,
    );
    if (!mounted || book.id != widget.book.id || region != widget.region) {
      return;
    }
    setState(() {
      _file = file;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final file = _file;
    final region = widget.region;
    final colors = Theme.of(context).colorScheme;
    final ink = Prefs().eInkMode;
    final unavailable = Icon(Icons.broken_image_outlined,
        color: colors.onSurfaceVariant, size: 20);
    // The real page ratio is unknown until PDFium opens the document. Reserve
    // space from the normalized selection and contain the image once decoded.
    // A cold thumbnail above a tapped note must not move that note on return.
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      constraints: BoxConstraints(
        minHeight: 40,
        maxHeight: widget.compact ? 84 : 150,
      ),
      decoration: BoxDecoration(
        color: file == null ? colors.surfaceContainerHighest : Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: ink
              ? colors.onSurface
              : widget.accentColor.withValues(alpha: 0.7),
          width: 1.4,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: AspectRatio(
        aspectRatio:
            (region.right - region.left) / (region.bottom - region.top),
        child: _loading
            ? ink || MediaQuery.disableAnimationsOf(context)
                ? Icon(Icons.image_outlined, color: colors.onSurfaceVariant)
                : const Center(
                    child: SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
            : file == null
                ? unavailable
                : Image.file(
                    file,
                    fit: BoxFit.contain,
                    errorBuilder: (_, __, ___) => unavailable,
                  ),
      ),
    );
  }
}
