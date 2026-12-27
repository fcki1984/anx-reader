import 'package:anx_reader/utils/anx_ui.dart';
import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';

class ContinueReadingCard extends StatelessWidget {
  const ContinueReadingCard({
    super.key,
    required this.cover,
    required this.title,
    required this.detail,
    required this.progress,
    required this.local,
    required this.downloading,
    this.comic = false,
    this.canDownload = true,
    this.missing = false,
  });

  final Widget cover;
  final String title;
  final String detail;
  final String progress;
  final bool local;
  final bool downloading;
  final bool comic;
  final bool canDownload;
  final bool missing;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final l10n = L10n.of(context);
    final ink = Prefs().eInkMode;
    return LayoutBuilder(builder: (context, constraints) {
      final width = constraints.maxWidth;
      final compact = width < 330;
      final padding = compact ? 12.0 : 18.0;
      final coverWidth = math.min((width - padding * 2) * .30, 112.0);
      final foreground = colors.onPrimaryContainer;
      return CustomPaint(
        painter: ink ? null : _Hills(colors.primary),
        child: Container(
          decoration: ink
              ? BoxDecoration(
                  border: Border.all(color: foreground),
                  borderRadius: BorderRadius.circular(20))
              : null,
          padding: EdgeInsets.all(padding),
          child: Row(children: [
            SizedBox(width: coverWidth, height: coverWidth * 1.5, child: cover),
            SizedBox(width: compact ? 12 : 20),
            Expanded(
                child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                    comic
                        ? l10n.shelfComicReading
                        : l10n.bookshelfFilterReading,
                    style: TextStyle(
                        color: foreground,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 1)),
                const SizedBox(height: 4),
                Text(title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: compact ? 18 : 20,
                        height: 1.35,
                        color: foreground,
                        fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                DefaultTextStyle.merge(
                  style:
                      TextStyle(color: foreground, fontSize: 14, height: 1.45),
                  child: Wrap(spacing: 8, children: [
                    if (detail.isNotEmpty)
                      Text(detail,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                    Text(progress),
                  ]),
                ),
                const SizedBox(height: 14),
                DecoratedBox(
                  decoration: ShapeDecoration(
                      shape: const StadiumBorder(), color: colors.primary),
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                        horizontal: compact ? 10 : 16, vertical: 10),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Icon(
                          downloading
                              ? Icons.downloading
                              : local
                                  ? Icons.menu_book_outlined
                                  : canDownload && !missing
                                      ? Icons.file_download_outlined
                                      : Icons.cloud_off_outlined,
                          size: AnxUi.auxiliaryIcon,
                          color: colors.onPrimary),
                      const SizedBox(width: 8),
                      Flexible(
                          child: Text(
                              downloading
                                  ? l10n.commonDownloading
                                  : local
                                      ? comic
                                          ? l10n.shelfComicContinue
                                          : l10n.bookshelfContinue
                                      : missing
                                          ? l10n.bookCardComicMissing
                                          : canDownload
                                              ? l10n.bookshelfDownload
                                              : l10n.shelfComicNotLocal,
                              style: TextStyle(
                                  color: colors.onPrimary,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600))),
                    ]),
                  ),
                ),
              ],
            )),
          ]),
        ),
      );
    });
  }
}

class _Hills extends CustomPainter {
  const _Hills(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    canvas.translate(0, h);
    canvas.scale(w / 350, math.min(h / 180, 1.2));
    final paint = Paint()..color = color.withAlpha(12);
    canvas.drawPath(
        Path()
          ..moveTo(0, -66)
          ..quadraticBezierTo(37, -101, 95, -58)
          ..quadraticBezierTo(153, -15, 210, -46)
          ..cubicTo(261, -63, 295, -119, 350, -113)
          ..lineTo(350, 0)
          ..lineTo(0, 0)
          ..close(),
        paint);
    paint.color = color.withAlpha(18);
    canvas.drawPath(
        Path()
          ..moveTo(0, -26)
          ..quadraticBezierTo(50, -80, 96, -38)
          ..quadraticBezierTo(142, 4, 218, -11)
          ..cubicTo(287, -28, 293, -100, 350, -91)
          ..lineTo(350, 0)
          ..lineTo(0, 0)
          ..close(),
        paint);
    paint
      ..color = color.withAlpha(32)
      ..style = PaintingStyle.stroke
      ..strokeWidth = .65;
    for (double i = 0; i < 7; i++) {
      canvas.drawPath(
          Path()
            ..moveTo(203 + i * 14, 0)
            ..cubicTo(
                273 + i * 6, -29, 278 + i * 5, -94 + i * 6, 350, -109 + i * 6),
          paint);
    }
  }

  @override
  bool shouldRepaint(_Hills oldDelegate) => oldDelegate.color != color;
}
