import 'dart:async';

import 'package:anx_reader/utils/save_img.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/save_image_to_path.dart';
import 'package:anx_reader/utils/share_file.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:photo_view/photo_view.dart';

class ImageViewer extends StatefulWidget {
  final String image;
  final String bookName;

  const ImageViewer({
    super.key,
    required this.image,
    required this.bookName,
  });

  @override
  State<ImageViewer> createState() => _ImageViewerState();
}

class _ImageViewerState extends State<ImageViewer> {
  late PhotoViewController _controller;
  MemoryImage? _image;
  late String _type;

  @override
  void initState() {
    super.initState();
    _controller = PhotoViewController();
    _decodeImage();
  }

  @override
  void didUpdateWidget(ImageViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.image != oldWidget.image) {
      _controller.reset();
      _decodeImage();
    }
  }

  void _decodeImage() {
    try {
      final uri = UriData.parse(widget.image);
      _type = uri.mimeType.split('/').last;
      _image = MemoryImage(uri.contentAsBytes());
    } on FormatException catch (error) {
      _image = null;
      AnxLog.severe('Error decoding image: ${error.message}');
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _handleScroll(PointerScrollEvent event) {
    final double scrollDelta = event.scrollDelta.dy;
    final double currentScale = _controller.scale ?? 1.0;

    // Adjust sensitivity: negative delta = zoom in, positive = zoom out
    final double scaleFactor = scrollDelta > 0 ? 0.95 : 1.05;
    final double newScale = currentScale * scaleFactor;

    // Apply the new scale with constraints
    _controller.scale = newScale;
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    final reduced = MediaQuery.disableAnimationsOf(context);
    if (image == null) return const Center(child: Text('Error'));

    return Listener(
      onPointerSignal: (event) {
        if (event is PointerScrollEvent) {
          _handleScroll(event);
        }
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          PhotoView(
            key: ObjectKey(image),
            imageProvider: image,
            controller: _controller,
            strictScale: reduced,
            backgroundDecoration: const BoxDecoration(color: Colors.black),
            loadingBuilder: (context, event) => ColoredBox(
              color: Colors.black,
              child: reduced
                  ? const Center(
                      child: Icon(Icons.hourglass_top, color: Colors.white))
                  : const _ImageLoading(),
            ),
            minScale: PhotoViewComputedScale.contained * 0.8,
            maxScale: PhotoViewComputedScale.covered * 3,
          ),
          Positioned.fill(
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(18.0),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.start,
                      children: [
                        IconButton(
                          onPressed: () {
                            if (ModalRoute.of(context)?.isCurrent == true) {
                              Navigator.pop(context);
                            }
                          },
                          icon: const Icon(Icons.close, color: Colors.white),
                        ),
                      ],
                    ),
                    const Spacer(),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        IconButton(
                          onPressed: () {
                            SaveImg.downloadImg(
                                image.bytes, _type, widget.bookName);
                          },
                          icon: const Icon(Icons.download, color: Colors.white),
                        ),
                        IconButton(
                          onPressed: () async {
                            final path = await saveB64ImageToPath(
                              widget.image,
                              (await getAnxTempDir()).path,
                              "AnxReader_${widget.bookName}",
                            );

                            await shareFile(filePath: path);
                          },
                          icon: const Icon(Icons.share, color: Colors.white),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// Cached or quickly decoded illustrations should have no intermediate icon.
// A slow decode still needs feedback and the close button remains available.
class _ImageLoading extends StatefulWidget {
  const _ImageLoading();

  @override
  State<_ImageLoading> createState() => _ImageLoadingState();
}

class _ImageLoadingState extends State<_ImageLoading> {
  late final Timer _delay;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    _delay = Timer(const Duration(milliseconds: 220), () {
      setState(() => _visible = true);
    });
  }

  @override
  void dispose() {
    _delay.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _visible
      ? const Center(
          child: SizedBox(
            width: 88,
            child: LinearProgressIndicator(color: Colors.white),
          ),
        )
      : const SizedBox.expand();
}
