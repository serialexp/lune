from collections import Counter
import os
import re
from pathlib import Path
import tempfile
import unittest

import interactions as ix
import probes
import timed


class Interactions(unittest.TestCase):
    def test_pairs(self):
        entries = list(ix.cases())
        counts = dict(mixed=18, shuffle=8, boundary=102, fusion=32, calls=24, transition=8,
                      readiness=36, alias=4, pressure=24)
        self.assertEqual(Counter(k for k, _ in entries), counts)
        public = {tuple(probes.body(*entry)[1]) for entry in probes.cases()}
        for (kind, a), (other, b) in zip(entries[::2], entries[1::2]):
            self.assertEqual(kind, other)
            self.assertEqual(a[:-1], b[:-1])
            left, right = (ix.body(kind, spec)[1] for spec in (a, b))
            self.assertNotEqual(left, right)
            self.assertTrue(public.isdisjoint((tuple(left), tuple(right))))
            if kind in (*ix.frontend.KINDS, 'mixed', 'readiness', 'pressure'):
                self.assertEqual(probes.reference(kind, a, timed.TRIPS), probes.reference(kind, b, timed.TRIPS))
                if kind in ('fusion', 'mixed'):
                    self.assertCountEqual(left, right)
            elif kind == 'alias':
                self.assertEqual(left[:-1], right[:-1])
                self.assertEqual((a[-1], b[-1]), (4032, 4096))
            elif kind == 'shuffle':
                self.assertEqual((a[-1], b[-1]), (1, 4))
                self.assertEqual(len(left), len(right))
            else:
                width, load, addr, delta, shift = a
                self.assertEqual((shift, b[-1]), (0, 128))
                self.assertTrue(-load < delta < width <= delta+128)
                self.assertEqual(left[0], right[0])
                self.assertEqual(left[2:], right[2:])

    def test_store_edges_and_bad_ranges(self):
        for edge in (2048, 4096):
            widths = {s[0] for k, s in ix.cases() if k == 'boundary' and s[2] < edge < s[2]+s[0]}
            self.assertEqual(widths, {2, 4, 8, 16, 32})
        for spec in ((32, 32, 8192-32, 1, 0), (8, 8, 1024, -1, 0), (16, 4, 2048, 0, 0)):
            with self.assertRaises(ValueError):
                ix.body('boundary', spec)

    def test_shift_until_stable(self):
        spec = (32, 32, 4080, 1, 0)
        page = ix.initial()
        for n in (32, 33, timed.TRIPS):
            result = probes.reference('boundary', spec, n)[72:]
            self.assertEqual(result[512:544], page[4112:4113]*32)
            self.assertEqual(result[4080:4112], (page[543:544] if n == 32 else page[4112:4113]) + page[4112:4113]*31)
        result = probes.reference('boundary', (16, 8, 4088, 0, 0), 2)[72:]
        self.assertEqual(result[4088:4104], page[512:520]+bytes(8))

    def test_shuffle_lane_boundaries(self):
        page = ix.initial()
        result = probes.reference('shuffle', ('vpshufb', 32, 1), 1)[72:]
        self.assertEqual(result[512:544], page[512:528][::-1]+page[528:544][::-1])
        result = probes.reference('shuffle', ('vpshufd', 16, 1), 1)[72:]
        self.assertEqual(result[512:544], page[516:528]+page[512:516]+page[528:544])

    def test_linked_pairs_and_targets(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            cases = probes.build(root, image='interactions', timed=True)['cases']
            text = (root/'linked.txt').read_text()
        self.assertEqual(len(cases), 256)
        for a, b in zip(cases[::2], cases[1::2]):
            if a['kind'] == 'calls':
                count = a['spec'][0]
                self.assertEqual(a['instructions'], count+2)
                self.assertEqual(b['instructions'], 3*count+2)
                self.assertEqual(b['helper']%64, 0)
                self.assertEqual(b['helper_size'], 4)
            elif a['kind'] in ('transition', 'fusion', *ix.readiness.KINDS):
                self.assertEqual(a['size'], b['size'])
                self.assertEqual(a['instructions'], b['instructions'])
        for pattern, replacement in [(r'rdi\+r8\*1\+0x600', 'rdi+r9*1+0x600'),
                                     (r'call\s+\w+ <helper\d+>', 'call 0 <helper0>'),
                                     (r'je\s+\w+ <end\d+>', 'je 0 <end0>'),
                                     (r'(<helper\d+>:\n[^\n]+\n[^\n]+)ret', r'\1nop')]:
            damaged, n = re.subn(pattern, replacement, text, count=1)
            self.assertEqual(n, 1)
            with self.assertRaisesRegex(ValueError, 'probe '):
                probes.inspect(damaged, list(ix.cases()))

    def test_timed_diagnostics(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            report = probes.build(root, image='interactions', timed=True)
            self.assertIn('interactions.py', report['hashes'])
            self.assertIn('frontend.py', report['hashes'])
            self.assertIn('readiness.py', report['hashes'])
            with tempfile.TemporaryDirectory() as other:
                self.assertEqual(report, probes.build(Path(other), image='interactions', timed=True))
            cpu = min(os.sched_getaffinity(0))
            for index in (0, 17, 18, 25, 26, 126, 127, 128, 159, 182, 183, 186, 187, 190, 191,
                          199, 211, 223, 230, 231, 238, 239, 246, 247, 254, 255):
                case = report['cases'][index]
                expected = probes.reference(case['kind'], case['spec'], timed.TRIPS)
                self.assertEqual(len(expected), 8192+72)
                run = timed.observe(root/'probes', index, case, expected, cpu, cpu ^ 1, True)
                self.assertEqual(run['entry'], case['entry'])
