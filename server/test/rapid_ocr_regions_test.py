"""Synthetic detector output. Run with python3 -B test/rapid_ocr_regions_test.py."""
import contextlib
import io
import json
from pathlib import Path
import runpy
import sys
import types
import unittest
from unittest.mock import patch


class Heat:
    """The detector only needs a threshold mask and flat confidence scores."""
    shape = 145, 145

    def __init__(self):
        self.pixels = bytearray(int(x % 4 < 3 and y % 4 < 3)
                                for y in range(self.shape[0])
                                for x in range(self.shape[1]))

    def __ge__(self, value):
        return self

    def tobytes(self):
        return bytes(self.pixels)

    def ravel(self):
        return self.pixels


def worker():
    # Keep the test offline and independent of installed model/runtime packages.
    class Raster:
        def reshape(self, *args):
            return self

    numpy = types.SimpleNamespace(frombuffer=lambda *a, **k: Raster(), uint8=int)
    with patch.dict(sys.modules, {'numpy': numpy, 'onnxruntime': types.SimpleNamespace()}):
        return runpy.run_path(str(Path(__file__).parents[1] / 'tool' / 'rapid_ocr.py'))


class DenseScan(unittest.TestCase):
    def test_regions_after_1000(self):
        boxes = worker()['regions'](Heat())
        self.assertEqual(len(boxes), 36 * 36)
        self.assertGreater(min(boxes[-1][0:2]), .95)

    def test_frames_finish_the_exact_page(self):
        recognize = worker()['recognize']
        raster = b'P6\n2 2\n255\n' + bytes(12)
        for batch in (False, True):
            for count in (0, 63, 64, 65, 1296):
                with self.subTest(batch=batch, count=count):
                    def rows(*args):
                        return ({'text': str(n)} for n in range(count))

                    stream = io.BytesIO(raster * (2 if batch else 1))
                    result = io.StringIO()
                    with patch.dict(recognize.__globals__, read_page=rows):
                        with contextlib.redirect_stdout(result):
                            recognize(stream, None, None, batch)
                    page = 1
                    seen = []
                    for line in result.getvalue().splitlines():
                        reply = json.loads(line)
                        if isinstance(reply, dict):
                            self.assertEqual(reply['page'], page)
                            self.assertEqual(reply['offset'], len(seen))
                            seen.extend(reply['lines'])
                            if 'total' not in reply:
                                continue
                            self.assertEqual(reply['total'], count)
                        else:
                            if batch:
                                self.assertEqual(reply[0], page)
                                reply = reply[1]
                            seen.extend(reply)
                        self.assertEqual([int(row['text']) for row in seen], list(range(count)))
                        seen.clear()
                        page += 1
                    self.assertEqual(page, 3 if batch else 2)


if __name__ == '__main__':
    unittest.main()
