part of 'rapid_ocr.dart';

// OrtValue.value and createTensorWithDataList box every pixel and every
// character probability as Dart doubles. Work on typed native buffers instead.
// Check type and length before taking a view and consume it before release.
Float32List _floats(Arena arena, OrtValue value) {
  final api = OrtEnv.instance.ortApiPtr.ref;
  final info = arena<Pointer<ort.OrtTensorTypeAndShapeInfo>>();
  final type = arena<Int32>();
  final count = arena<Size>();
  final data = arena<Pointer<Void>>();
  OrtStatus.checkOrtStatus(api.GetTensorTypeAndShape.asFunction<
      ort.OrtStatusPtr Function(Pointer<ort.OrtValue>,
          Pointer<Pointer<ort.OrtTensorTypeAndShapeInfo>>)>()(value.ptr, info));
  try {
    OrtStatus.checkOrtStatus(api.GetTensorElementType.asFunction<
        ort.OrtStatusPtr Function(Pointer<ort.OrtTensorTypeAndShapeInfo>,
            Pointer<Int32>)>()(info.value, type));
    OrtStatus.checkOrtStatus(api.GetTensorShapeElementCount.asFunction<
        ort.OrtStatusPtr Function(Pointer<ort.OrtTensorTypeAndShapeInfo>,
            Pointer<Size>)>()(info.value, count));
    if (type.value != ONNXTensorElementDataType.float.value ||
        count.value <= 0) {
      throw const FormatException('Unexpected OCR tensor type');
    }
    OrtStatus.checkOrtStatus(api.GetTensorMutableData.asFunction<
        ort.OrtStatusPtr Function(
            Pointer<ort.OrtValue>, Pointer<Pointer<Void>>)>()(value.ptr, data));
    return data.value.cast<Float>().asTypedList(count.value);
  } finally {
    api.ReleaseTensorTypeAndShapeInfo.asFunction<
        void Function(Pointer<ort.OrtTensorTypeAndShapeInfo>)>()(info.value);
  }
}

T _infer<T>(OrtSession session, img.Image pixels, int width,
        T Function(Float32List) consume) =>
    using((arena) {
      final shape = arena<Int64>(4);
      shape.asTypedList(4).setAll(0, [1, 3, pixels.height, width]);
      final ptr = arena<Pointer<ort.OrtValue>>();
      OrtStatus.checkOrtStatus(
          OrtEnv.instance.ortApiPtr.ref.CreateTensorAsOrtValue.asFunction<
                  ort.OrtStatusPtr Function(
                      Pointer<ort.OrtAllocator>,
                      Pointer<Int64>,
                      int,
                      int,
                      Pointer<Pointer<ort.OrtValue>>)>()(
              OrtAllocator.instance.ptr,
              shape,
              4,
              ONNXTensorElementDataType.float.value,
              ptr));
      final input = OrtValueTensor(ptr.value);
      final run = OrtRunOptions();
      List<OrtValue?> outputs = [];
      try {
        final data = _floats(arena, input);
        final size = width * pixels.height;
        if (width > pixels.width) data.fillRange(0, data.length, 0);
        // RapidOCR expects BGR CHW normalized to [-1, 1], zero right padding.
        for (final pixel in pixels) {
          final i = pixel.y * width + pixel.x;
          final alpha = pixel.aNormalized.toDouble();
          data[i] = 1.0 - 2 * alpha * (1 - pixel.bNormalized);
          data[i + size] = 1.0 - 2 * alpha * (1 - pixel.gNormalized);
          data[i + 2 * size] = 1.0 - 2 * alpha * (1 - pixel.rNormalized);
        }
        outputs = session.run(run, {session.inputNames.single: input});
        return consume(_floats(arena, outputs.single!));
      } finally {
        for (final output in outputs) {
          output?.release();
        }
        input.release();
        run.release();
      }
    });

List<OcrLine> _readPage(Uint8List png, OrtSession detector,
    OrtSession recognizer, List<String> keys) {
  final decoded = img.decodePng(png);
  if (decoded == null) throw const FormatException('Invalid OCR page');
  final source = decoded.numChannels < 3 || decoded.hasPalette
      ? decoded.convert(format: img.Format.uint8, numChannels: 4)
      : decoded;
  final scale = min(1.0, 1280 / max(source.width, source.height));
  int side(int n) => max(1, (n * scale / 32).round()) * 32;
  final w = side(source.width), h = side(source.height);
  final page = img.copyResize(source,
      width: w, height: h, interpolation: img.Interpolation.linear);
  final regions = _infer(detector, page, w, (heat) => _regions(heat, w, h));
  final lines = <OcrLine>[];
  for (final rect in regions) {
    final x = (rect.left * source.width).floor();
    final y = (rect.top * source.height).floor();
    final crop = img.copyCrop(source,
        x: x,
        y: y,
        width: (rect.right * source.width).ceil() - x,
        height: (rect.bottom * source.height).ceil() - y);
    final width = (crop.width * 48 / crop.height).ceil().clamp(1, 2048);
    final strip = img.copyResize(crop,
        width: width, height: 48, interpolation: img.Interpolation.linear);
    final padded = max(320, ((width + 7) ~/ 8) * 8);
    final line = _infer(recognizer, strip, padded,
        (scores) => _decode(scores, keys, rect, width / padded));
    if (line != null) lines.add(line);
  }
  return lines;
}

// Connected components on the DB probability map. The model predicts
// shrunken text interiors. Restore margins before cropping the original.
List<Rect> _regions(Float32List heat, int w, int h) {
  if (heat.length != w * h) {
    throw const FormatException('Unexpected OCR heatmap');
  }
  final queue = Int32List(heat.length);
  final rects = <Rect>[];
  for (int i = 0; i < heat.length && rects.length < 1000; i++) {
    if (heat[i] < .3) continue;
    int x0 = i % w, x1 = x0, y0 = i ~/ w, y1 = y0;
    int end = 1;
    queue[0] = i;
    var total = heat[i];
    heat[i] = 0;
    for (int j = 0; j < end; j++) {
      final k = queue[j], x = k % w, y = k ~/ w;
      x0 = min(x0, x);
      x1 = max(x1, x);
      y0 = min(y0, y);
      y1 = max(y1, y);
      for (int r = max(0, y - 1); r <= min(h - 1, y + 1); r++) {
        for (int c = max(0, x - 1); c <= min(w - 1, x + 1); c++) {
          final index = r * w + c;
          if (heat[index] >= .3) {
            queue[end++] = index;
            total += heat[index];
            heat[index] = 0;
          }
        }
      }
    }
    final width = x1 - x0 + 1, height = y1 - y0 + 1;
    if (min(width, height) < 3 || total / end < .5) continue;
    final pad = .8 * width * height / (width + height);
    rects.add(Rect.fromLTRB(max(0, (x0 - pad) / w), max(0, (y0 - pad) / h),
        min(1, (x1 + 1 + pad) / w), min(1, (y1 + 1 + pad) / h)));
  }
  rects.sort((a, b) => a.center.dy.compareTo(b.center.dy));
  // Sort boxes on the same baseline left to right.
  for (int i = 1; i < rects.length; i++) {
    for (int j = i; j > 0; j--) {
      final a = rects[j - 1], b = rects[j];
      if ((a.center.dy - b.center.dy).abs() > min(a.height, b.height) * .5 ||
          a.left <= b.left) {
        break;
      }
      rects[j - 1] = b;
      rects[j] = a;
    }
  }
  return rects;
}

// Greedy CTC. Use the midpoints between character peaks as approximate
// selection boundaries. Positions come from the unpadded part of the strip.
OcrLine? _decode(
    Float32List data, List<String> keys, Rect box, double fraction) {
  if (data.length % keys.length != 0) {
    throw const FormatException('Unexpected OCR vocabulary');
  }
  final steps = data.length ~/ keys.length;
  final letters = <String>[];
  final centers = <double>[];
  var previous = 0, confidence = 0.0;
  for (var t = 0; t < steps && t < steps * fraction; t++) {
    final offset = t * keys.length;
    var best = 0;
    for (var j = 1; j < keys.length; j++) {
      if (data[offset + j] > data[offset + best]) best = j;
    }
    if (best != 0 && best != previous) {
      letters.add(keys[best]);
      confidence += data[offset + best];
      centers.add(min(1.0, (t + .5) / (steps * fraction)));
    }
    previous = best;
  }
  if (letters.isEmpty || confidence / letters.length < .5) return null;
  final text = letters.join().trim();
  if (text.isEmpty) return null;
  final start = letters.indexWhere((s) => s.trim().isNotEmpty);
  double boundary(int i) {
    if (i == 0) return box.left;
    if (i == centers.length) return box.right;
    return box.left + box.width * (centers[i - 1] + centers[i]) / 2;
  }

  final boxes = List.generate(
      text.runes.length,
      (i) => Rect.fromLTRB(
          boundary(start + i), box.top, boundary(start + i + 1), box.bottom));
  return OcrLine(text: text, box: box, charBoxes: boxes);
}
