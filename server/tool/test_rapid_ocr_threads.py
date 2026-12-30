import importlib.util
from pathlib import Path
import sys
import types
import unittest
from unittest.mock import patch


class Options:
    def __init__(self):
        self.intra_op_num_threads = 0
        self.inter_op_num_threads = 0
        self.enable_cpu_mem_arena = True


class RapidOcrThreadTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        numpy = types.ModuleType('numpy')
        runtime = types.ModuleType('onnxruntime')
        runtime.SessionOptions = Options
        modules = {'numpy': numpy, 'onnxruntime': runtime}
        path = Path(__file__).with_name('rapid_ocr.py')
        with patch.dict(sys.modules, modules):
            spec = importlib.util.spec_from_file_location('rapid_ocr_tested', path)
            cls.ocr = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(cls.ocr)

    def test_only_allowed_intra_op_counts_are_applied(self):
        for threads in (1, 2, 4):
            options = self.ocr.session_options(threads)
            self.assertEqual(options.intra_op_num_threads, threads)
            self.assertEqual(options.inter_op_num_threads, 1)
            self.assertFalse(options.enable_cpu_mem_arena)

    def test_rejects_noncanonical_or_unsupported_values(self):
        for value in (0, 3, 8, 2.0, '02', '2.0', 'four', None):
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.ocr.session_options(value)


if __name__ == '__main__':
    unittest.main()
