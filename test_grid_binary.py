"""Binary layout, Python writer, and Odin reader checks.

Run with: python3 -m unittest -v test_grid_binary.py
"""

import contextlib
import io
import random
import shutil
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
        if words[row * stride + col // 32] & (1 << (col % 32))
    }


class BinaryGridTests(unittest.TestCase):
    def test_row_count_tail_bits_and_exact_flag_count(self):
        for rows in (1, 2, 7):
            for cols in (1, 2, 8, 30, 31, 32, 33, 63, 64, 65, 97):
                for count in sorted({0, 1, rows * cols // 2, rows * cols}):
                    with self.subTest(rows=rows, cols=cols, count=count):
                        random.seed(713111)
                        words = generate(rows, cols, count)
                        stride = (cols + 1 + 31) // 32
                        self.assertEqual(len(words), rows * stride)
                        self.assertEqual(sum(word.bit_count() for word in words), count)
                        self.assertEqual(len(decode(rows, cols, words)), count)
                        mask = (1 << (cols % 32)) - 1
                        for row in range(rows):
                            start = row * stride
                            self.assertEqual(words[start + stride - 1] & ~mask, 0)
                            self.assertEqual(words[start + stride - 1] >> 31, 0)

    def test_known_coordinates_across_word_boundaries(self):
        indices = [0, 31, 32, 64, 194]
        with patch("gen_grid_binary.random.randrange", side_effect=indices):
            words = generate(3, 65, len(indices))
        self.assertEqual(decode(3, 65, words), {divmod(i, 65) for i in indices})
        self.assertEqual(list(words), [(1 << 31) | 1, 1, 1, 0, 0, 0, 0, 0, 1])


class WriterCLITests(unittest.TestCase):
    def test_header_payload_and_tail_bits(self):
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
                    word_count = rows * stride
                    self.assertEqual(len(data), 20 + word_count * 4)
                    words = struct.unpack_from(f"<{word_count}I", data, 20)
                    self.assertEqual(len(decode(rows, cols, words)), count)
                    self.assertEqual(sum(word.bit_count() for word in words), count)
                    mask = (1 << (cols % 32)) - 1
                    for row in range(rows):
                        self.assertEqual(words[(row + 1) * stride - 1] & ~mask, 0)

    def test_expected_sizes_for_small_and_word_width_grids(self):
        self.assertEqual(len(generate(8, 8, 0)), 8)
        self.assertEqual(len(generate(8, 31, 0)), 8)
        self.assertEqual(len(generate(8, 32, 0)), 16)
        self.assertEqual(len(generate(8, 64, 0)), 24)


@unittest.skipUnless(shutil.which("odin"), "Odin compiler required for reader tests")
class OdinReaderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(prefix="grid-reader-tests-")
        cls.addClassCleanup(temp.cleanup)
        cls.binary = Path(temp.name) / "grid-neighbors"
        cls.path = Path(temp.name) / "grid.bin"
        subprocess.run(["odin", "build", ".", f"-out:{cls.binary}"], cwd=ROOT, check=True)

    def run_reader(self, data):
        self.path.write_bytes(data)
        return subprocess.run([self.binary, self.path], capture_output=True, text=True, check=True)

    def test_counts_at_grid_word_and_strip_edges(self):
        for rows, cols, distance, flags in (
            (1, 1, 1, []),
            (1, 1, 1, [(0, 0)]),
            (1, 33, 2, [(0, 0), (0, 32)]),
            (5, 1, 1, [(0, 0), (4, 0)]),
            (3, 32, 0, [(0, 31), (2, 0)]),
            (7, 65, 3, [(0, 31), (2, 32), (6, 64)]),
            (64, 64, 1, [(0, 0), (63, 63)]),
            (129, 96, 8, [(0, 32), (63, 31), (64, 32), (128, 95)]),
        ):
            with self.subTest(rows=rows, cols=cols, distance=distance):
                indices = [r * cols + c for r, c in flags]
                with patch("gen_grid_binary.random.randrange", side_effect=indices):
                    words = generate(rows, cols, len(flags))
                header = struct.pack("<IIIQ", distance, rows, cols, len(flags))
                result = self.run_reader(header + struct.pack(f"<{len(words)}I", *words))
                self.assertIn(f"grid size words {len(words)}", result.stdout.splitlines())
                expected = sum(
                    any(abs(r - y) + abs(c - x) <= distance for y, x in flags)
                    for r in range(rows) for c in range(cols)
                )
                self.assertRegex(result.stdout, rf"(?m)^(?:final count is |result: ){expected}$")

    def test_rejects_extra_padding_rows_and_missing_rows(self):
        header = struct.pack("<IIIQ", 1, 2, 8, 1)
        for words in ([0, 1, 0, 0], [1]):
            with self.subTest(words=words):
                result = self.run_reader(header + struct.pack(f"<{len(words)}I", *words))
                self.assertIn("invalid grid file", result.stderr)


if __name__ == "__main__":
    unittest.main()
