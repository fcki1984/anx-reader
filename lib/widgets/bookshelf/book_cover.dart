import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anx_sync_core/cover_format.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:flutter/material.dart';

class BookCover extends StatelessWidget {
  const BookCover({
    super.key,
    required this.book,
    this.height,
    this.width,
    this.radius,
  });

  final Book book;
  final double? height;
  final double? width;
  final double? radius;

  @override
  Widget build(BuildContext context) {
    final double effectiveRadius = radius ?? 8;
    final BorderRadius borderRadius = BorderRadius.circular(effectiveRadius);

    Widget child;

    // Let FileImage load once through the image cache. Missing files use
    // the same fallback as corrupt covers, without a synchronous stat.
    if (book.coverPath.isNotEmpty) {
      final file = File(book.coverFullPath);
      child = LayoutBuilder(builder: (context, size) {
        final dpr = MediaQuery.devicePixelRatioOf(context);
        // Share thumbnail sizes while a desktop window or a Hero resizes.
        // Leave the original file and full-size views intact.
        int? pixels(double extent) => extent.isFinite && extent > 0
            ? ((extent * dpr / 64).ceil() * 64)
            : null;
        final w = pixels(size.maxWidth);
        final h = pixels(size.maxHeight);
        final source = FileImage(file);
        return Image(
          image: w == null && h == null
              ? source
              : ResizeImage(source,
                  width: w, height: h, policy: ResizeImagePolicy.fit),
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => _VectorOrTitleCover(
            key: ValueKey(file.path),
            file: file,
            fallback:
                GeneratedBookCover(title: book.title, author: book.author),
          ),
        );
      });
    } else {
      child = GeneratedBookCover(title: book.title, author: book.author);
    }

    final RoundedSuperellipseBorder borderShape = RoundedSuperellipseBorder(
      borderRadius: borderRadius,
      side: const BorderSide(
        width: 0.3,
        color: Colors.grey,
      ),
    );

    return SizedBox(
      height: height,
      width: width,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: ShapeDecoration(
          shape: borderShape,
        ),
        child: ClipRSuperellipse(
          borderRadius: borderRadius,
          child: child,
        ),
      ),
    );
  }
}

// Keep FileImage's normal thumbnail cache. Probe only failed raster images.
// flutter_svg uses a local vector parser (no WebView and no network loader).
class _VectorOrTitleCover extends StatefulWidget {
  const _VectorOrTitleCover(
      {super.key, required this.file, required this.fallback});
  final File file;
  final Widget fallback;
  @override
  State<_VectorOrTitleCover> createState() => _VectorOrTitleCoverState();
}

class _VectorOrTitleCoverState extends State<_VectorOrTitleCover> {
  late final _data = _load();
  Future<Uint8List?> _load() async {
    final file = widget.file;
    try {
      final length = await file.length();
      if (length <= 0 || length > 4 * 1024 * 1024) return null;
      final data = await file.readAsBytes();
      return hasSvgRoot(data) ? data : null;
    } on FileSystemException {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
        future: _data,
        builder: (context, snapshot) {
          final bytes = snapshot.data;
          if (bytes == null) return widget.fallback;
          return SvgPicture.memory(
            bytes,
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => widget.fallback,
            placeholderBuilder: (_) => widget.fallback,
          );
        },
      );
}

class GeneratedBookCover extends StatelessWidget {
  const GeneratedBookCover(
      {super.key, required this.title, required this.author});

  final String title;
  final String author;

  // Calculate text color based on background brightness
  Color _getContrastColor(Color backgroundColor) {
    final brightness = ThemeData.estimateBrightnessForColor(backgroundColor);
    return brightness == Brightness.dark ? Colors.white : Colors.black;
  }

  @override
  Widget build(BuildContext context) {
    // Default cover with responsive text and icon
    return LayoutBuilder(
      builder: (context, constraints) {
        // Generated covers are artwork. Keep their typography inside the
        // cover even in compact search results and folder thumbnails.
        final coverWidth =
            math.min(constraints.maxWidth, constraints.maxHeight);

        // Calculate responsive sizes based on width
        final titleFontSize = coverWidth * 0.12;
        final authorFontSize = coverWidth * 0.08;
        final iconSize = coverWidth * 0.8;
        final padding = coverWidth * 0.08;

        final backgroundColor =
            Colors.primaries[title.hashCode % Colors.primaries.length].shade200;
        final textColor = _getContrastColor(backgroundColor);

        final showTitle = Prefs().showBookTitleOnDefaultCover;
        final showAuthor = Prefs().showAuthorOnDefaultCover;

        return Container(
          color: backgroundColor,
          child: Stack(
            children: [
              // Text content (title at top, author at bottom)
              if (showTitle || showAuthor)
                Padding(
                  padding: EdgeInsets.all(padding),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Title at top
                      if (showTitle)
                        Text(
                          title,
                          textScaler: TextScaler.noScaling,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: titleFontSize,
                            fontWeight: FontWeight.bold,
                            color: textColor,
                            height: 1.2,
                          ),
                        ),
                      const Spacer(),
                      // Author at bottom
                      if (showAuthor)
                        Text(
                          author,
                          textScaler: TextScaler.noScaling,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: authorFontSize,
                            fontWeight: FontWeight.w300,
                            color: textColor,
                          ),
                        ),
                    ],
                  ),
                ),
              // Icon at bottom right corner with rotation
              Positioned(
                right: -padding * 0.8,
                bottom: -padding * 0.5,
                child: Transform.rotate(
                  angle: 15 * math.pi / 180, // 15 degrees in radians
                  child: Icon(
                    Icons.book,
                    size: iconSize,
                    color: textColor.withValues(alpha: 0.1),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
