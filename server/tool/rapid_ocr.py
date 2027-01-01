"""Cropped P6 rasters in, JSON lines out. No filesystem output or network.

Matches lib/service/pdf_ocr/rapid_inference.dart (PP-OCRv4, BGR, DB and CTC).
The wheel is only a pinned ZIP container for the two ONNX graphs. Never import
it, install it, or execute its Python sources.
"""
import hashlib
import io
import json
import math
import sys
import zipfile

import numpy as np
import onnxruntime as ort


def thread_count(raw=1):
    try:
        value = int(raw)
    except (TypeError, ValueError) as error:
        raise ValueError('Invalid thread count') from error
    if str(value) != str(raw) or value not in (1, 2, 4):
        raise ValueError('Invalid thread count')
    return value


def session_options(threads=1):
    threads = thread_count(threads)
    options = ort.SessionOptions()
    options.intra_op_num_threads = threads
    options.inter_op_num_threads = 1
    options.enable_cpu_mem_arena = False
    return options


def models(path, threads=1):
    options = session_options(threads)
    with open(path, 'rb') as file:
        data = file.read(14915193)
    if len(data) != 14915192 or hashlib.sha256(data).hexdigest() != (
        '971d7d5f223a7a808662229df1ef69893809d8457d834e6373d3854bc1782cbf'
    ):
        raise ValueError('Invalid RapidOCR package')
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        for name in ('det', 'rec'):
            graph = archive.read(f'rapidocr_onnxruntime/models/ch_PP-OCRv4_{name}_infer.onnx')
            yield ort.InferenceSession(graph, options, providers=['CPUExecutionProvider'])


def infer(model, image, width, height, padded):
    """Bilinear resize in strips to bound temporary memory on full pages."""
    data = np.zeros((height, padded, 3), dtype=np.float32)
    x = np.arange(width, dtype=np.float32) * (image.shape[1] / width)
    left = x.astype(np.int32)
    right = (left + 1).clip(max=image.shape[1] - 1)
    dx = (x - left).astype(np.float32)[:, None]
    for row in range(height):
        y = row * image.shape[0] / height
        top, bottom = int(y), min(int(y) + 1, image.shape[0] - 1)
        dy = y - top
        pixels = image[top] * (1 - dy) + image[bottom] * dy
        data[row, :width] = (pixels[left] * (1 - dx) + pixels[right] * dx) / 127.5 - 1
    tensor = np.ascontiguousarray(data[:, :, ::-1].transpose(2, 0, 1)[None])
    return model.run(None, {model.get_inputs()[0].name: tensor})[0]


def regions(heat):
    height, width = heat.shape
    mask = bytearray((heat >= .3).tobytes())
    scores = heat.ravel()
    boxes = []
    pos = 0
    while True:
        pos = mask.find(b'\x01', pos)
        if pos < 0:
            break
        mask[pos] = 0
        queue = [pos]
        y0, x0 = divmod(pos, width)
        x1, y1, total = x0, y0, 0.
        for index in queue:
            y, x = divmod(index, width)
            total += float(scores[index])
            x0, x1, y0, y1 = min(x0, x), max(x1, x), min(y0, y), max(y1, y)
            for row in range(max(y - 1, 0), min(y + 2, height)):
                start = row * width
                for item in range(start + max(x - 1, 0), start + min(x + 2, width)):
                    if mask[item]:
                        mask[item] = 0
                        queue.append(item)
        w, h = x1 - x0 + 1, y1 - y0 + 1
        if min(w, h) < 3 or total < len(queue) * .5:
            continue
        pad = .8 * w * h / (w + h)
        boxes.append([max(0., (x0 - pad) / width), max(0., (y0 - pad) / height),
                      min(1., (x1 + 1 + pad) / width), min(1., (y1 + 1 + pad) / height)])
    boxes.sort(key=lambda b: b[1] + b[3])
    for i in range(1, len(boxes)):
        for j in range(i, 0, -1):
            a, b = boxes[j - 1], boxes[j]
            if a[0] <= b[0] or abs(a[1] + a[3] - b[1] - b[3]) > min(a[3] - a[1], b[3] - b[1]):
                break
            boxes[j - 1], boxes[j] = b, a
    return boxes


def read_page(detector, recognizer, image):
    height, width = image.shape[:2]
    scale = min(1., 1280 / max(height, width))
    w, h = [max(1, int(n * scale / 32 + .5)) * 32 for n in (width, height)]
    heat = infer(detector, image, w, h, w)[0, 0]
    keys = ['', *recognizer.get_modelmeta().custom_metadata_map['character'].split('\n'), ' ']
    for box in regions(heat):
        l, t, r, b = box
        crop = image[int(t * height):math.ceil(b * height), int(l * width):math.ceil(r * width)]
        size = min(2048, math.ceil(crop.shape[1] * 48 / crop.shape[0]))
        padded = max(320, (size + 7) // 8 * 8)
        scores = infer(recognizer, crop, size, 48, padded)[0]
        if scores.shape[1] != len(keys):
            raise ValueError('Invalid vocabulary')
        steps = scores.shape[0] * size / padded
        previous, confidence, chars, centers = 0, 0., [], []
        for i, index in enumerate(scores[:math.ceil(steps)].argmax(axis=1)):
            if index != 0 and index != previous:
                chars.append(keys[index])
                centers.append(min(1., (i + .5) / steps))
                confidence += float(scores[i, index])
            previous = index
        text = ''.join(chars)
        if not text.strip() or confidence < len(chars) * .5:
            continue
        edges = [l, *[l + (r - l) * (a + c) / 2 for a, c in zip(centers, centers[1:])], r]
        start = len(text) - len(text.lstrip())
        yield {'text': text.strip(), 'box': box,
               'charBoxes': [[edges[i], t, edges[i + 1], b] for i in range(start, len(text.rstrip()))]}


def recognize(stream, det, rec, batch=False):
    # The server submits one complete P6 raster and waits for its reply
    # before sending another. Read exactly its pixels, never the next header.
    sequence = 0
    while True:
        magic = stream.readline(4)
        if batch and not magic:
            return
        if magic != b'P6\n':
            raise ValueError('Expected P6 raster')
        width, height = map(int, stream.readline(32).split())
        if not (1 < width <= 1920 and 1 < height <= 1920 and stream.readline(5) == b'255\n'):
            raise ValueError('Invalid raster')
        data = stream.read(width * height * 3)
        if not batch and stream.read(1):
            raise ValueError('Trailing raster data')
        rgb = np.frombuffer(data, dtype=np.uint8).reshape(height, width, 3)
        sequence += 1
        # A page may include thousands of character boxes. Frame the output
        # without committing any partial page if inference later fails.
        lines, offset = [], 0
        for line in read_page(det, rec, rgb):
            lines.append(line)
            if len(lines) == 64:
                print(json.dumps({'page': sequence, 'offset': offset, 'lines': lines},
                                 ensure_ascii=False), flush=True)
                offset += len(lines)
                lines = []
        del rgb, data
        if offset:
            reply = {'page': sequence, 'offset': offset, 'lines': lines,
                     'total': offset + len(lines)}
        else:
            reply = [sequence, lines] if batch else lines
        print(json.dumps(reply, ensure_ascii=False), flush=True)
        if not batch:
            return


if __name__ == '__main__':
    if len(sys.argv) == 1:  # Runtime probe. No model download.
        sys.exit(0)
    threads = 1
    if len(sys.argv) >= 3 and sys.argv[2] != 'read':
        threads = thread_count(sys.argv[2])
    det, rec = models(sys.argv[1], threads)
    if len(sys.argv) == 2:  # Verify both graphs before activating an installation.
        sys.exit(0)
    recognize(sys.stdin.buffer, det, rec, batch=sys.argv[-1] == 'batch')
