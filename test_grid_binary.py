"""Binary layout and Python writer CLI checks.

Run with: python3 -m unittest -v test_grid_binary.py
"""

import contextlib
import io
import random
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from gen_grid_binary import generate_random_binary_grid


ROOT = Path(__file__).resolve().parent


def generate(rows, cols, count):
    with contextlib.redirect_stdout(io.StringIO()):
        return generate_random_binary_grid(rows, cols, count)


def decode(rows, cols, words):
    stride = (cols + 1 + 31) // 32
    return {
        (row, col)
        for row in range(rows)
        for col in range(cols)
        if words[(row + 1) * stride + col // 32] & (1 << (col % 32))
    }


class BinaryGridTests(unittest.TestCase):
    def test_padding_rows_tail_bits_and_exact_flag_count(self):
        for rows in (1, 2, 7):
            for cols in (1, 2, 8, 30, 31, 32, 33, 63, 64, 65, 97):
                for count in sorted({0, 1, rows * cols // 2, rows * cols}):
                    with self.subTest(rows=rows, cols=cols, count=count):
                        random.seed(713111)
                        words = generate(rows, cols, count)
                        stride = (cols + 1 + 31) // 32
                        self.assertEqual(len(words), (rows + 2) * stride)
                        self.assertEqual(sum(word.bit_count() for word in words), count)
                        self.assertEqual(len(decode(rows, cols, words)), count)
                        self.assertTrue(all(word == 0 for word in words[:stride]))
                        self.assertTrue(all(word == 0 for word in words[-stride:]))
                        mask = (1 << (cols % 32)) - 1
                        for row in range(rows):
                            start = (row + 1) * stride
                            self.assertEqual(words[start + stride - 1] & ~mask, 0)
                            self.assertEqual(words[start + stride - 1] >> 31, 0)

    def test_known_coordinates_across_word_boundaries(self):
        indices = [0, 31, 32, 64, 194]
        with patch("gen_grid_binary.random.randrange", side_effect=indices):
            words = generate(3, 65, len(indices))
        self.assertEqual(decode(3, 65, words), {divmod(i, 65) for i in indices})
        self.assertEqual(words[3], (1 << 0) | (1 << 31))
        self.assertEqual(words[4], 1)
        self.assertEqual(words[5], 1)
        self.assertEqual(words[11], 1)


class WriterCLITests(unittest.TestCase):
    def test_header_payload_and_padding(self):
        with tempfile.TemporaryDirectory(prefix="grid-writer-tests-") as temp:
            for rows, cols, percentage, distance in (
                (8, 8, 10, 1), (8, 8, 0, 5), (8, 8, 100, 1),
                (1, 31, 10, 0), (1, 33, 10, 2), (7, 65, 10, 8),
                (2, 32, 10, 31), (3, 64, 100, 255),
            ):
                with self.subTest(rows=rows, cols=cols, percentage=percentage):
                    path = Path(temp) / "grid.bin"
                    subprocess.run(
                        [sys.executable, str(ROOT / "gen_grid_binary.py"),
                         str(rows), str(cols), str(percentage), str(distance), str(path)],
                        check=True, capture_output=True, text=True,
                    )
                    data = path.read_bytes()
                    count = int(rows * cols * (percentage / 100.0))
                    self.assertEqual(struct.unpack_from("<IIIQ", data), (distance, rows, cols, count))
                    stride = (cols + 1 + 31) // 32
                    word_count = (rows + 2) * stride
                    self.assertEqual(len(data), 20 + word_count * 4)
                    words = struct.unpack_from(f"<{word_count}I", data, 20)
                    self.assertEqual(len(decode(rows, cols, words)), count)
                    self.assertEqual(sum(word.bit_count() for word in words), count)
                    self.assertTrue(all(word == 0 for word in words[:stride]))
                    self.assertTrue(all(word == 0 for word in words[-stride:]))
                    mask = (1 << (cols % 32)) - 1
                    for row in range(rows):
                        self.assertEqual(words[(row + 2) * stride - 1] & ~mask, 0)

    def test_expected_sizes_for_small_and_word_width_grids(self):
        self.assertEqual(len(generate(8, 8, 0)), 10)
        self.assertEqual(len(generate(8, 31, 0)), 10)
        self.assertEqual(len(generate(8, 32, 0)), 20)
        self.assertEqual(len(generate(8, 64, 0)), 30)


if __name__ == "__main__":
    unittest.main()
