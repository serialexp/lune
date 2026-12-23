import os
import re
import sys
import tempfile
import unittest
from pathlib import Path

from search import body, covers, memory_floor, search, transfers
from witness import emit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'blind'))
import trial


class BoundTests(unittest.TestCase):
    def test_transfer_floor(self):
        self.assertEqual(memory_floor(), (3, 6))
        self.assertEqual(transfers(0), 0)
        self.assertEqual(transfers(33), 2)
        self.assertEqual(transfers(3), 2)
        with self.assertRaises(ValueError):
            transfers(-1)

    def test_interval_search(self):
        with self.assertRaises(ValueError):
            list(covers(11))
        layouts = list(covers(10))
        self.assertEqual(len(layouts), len(set(layouts)))
        for layout in layouts:
            hits = [0] * 40
            for start, width in layout:
                for i in range(start, start + width):
                    hits[i] += 1
            self.assertGreater(min(hits), 0)
            for start, width in layout:
                self.assertIn(1, hits[start:start + width])
        # Independent enumeration of every two-block cover.
        self.assertEqual({x for x in layouts if len(x) == 2}, {
            ((0, a), (40-b, b)) for a in (4, 8, 16, 32) for b in (4, 8, 16, 32) if a+b >= 40
        })
        self.assertEqual(min(map(len, covers(10, (4, 8, 16)))), 3)

    def test_direct_remainder(self):
        p, base = 1000000007, 1 << 64
        magic = 18446743945
        maximum = (1 << 32) - 1 + p - 1
        self.assertTrue(0 <= (magic*p-base)*maximum < base)
        for q in range(6):
            for x in (q*p, q*p+1, (q+1)*p-1, maximum):
                self.assertEqual(((x*magic % base)*p) // base, x % p)

    def test_all_minima_and_reconstructed_prefix(self):
        count = 0
        with tempfile.TemporaryDirectory() as tmp:
            for layout, options, code in search():
                self.assertGreaterEqual(len(code), 26)
                if len(code) == 26:
                    count += 1
                    self.check_trace(tmp, code)
            self.assertEqual(count, 10)
            with self.assertRaises(ValueError):
                tuple(body(((0, 32), (32, 8)), patch='rebuild'))
            self.check_trace(tmp, tuple(body(((0, 8), (8, 32)), checksum='early', patch='rebuild')))
            self.check_trace(tmp, tuple(body(((0, 4), (4, 4), (8, 32)), patch='word')))
            for checksum in ('direct', 'early'):
                self.check_trace(tmp, tuple(body(((0, 8), (8, 32)), 'reg', checksum, True, 'rebuild')))

    def check_trace(self, tmp, code):
        path = Path(tmp) / 'entry.S'
        path.write_text(emit(code))
        with trial.compiled(path) as (exe, meta):
            dis = meta['disassembly'].split('<round_trip>:', 1)[1]
            # Objdump wraps long byte sequences and prints relocation records.
            ops = re.findall(r'^\s*[0-9a-f]+:\t[^\t\n]+\t([a-z]+)', dis, re.M)
            self.assertEqual(len(ops), len(code))
            self.assertEqual(ops[-1], 'ret')
            trial.measure(exe, min(os.sched_getaffinity(0)), 1234)
