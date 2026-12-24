from collections import Counter
from pathlib import Path
import tempfile
import unittest

import reader_results
import spacing


class Spacing(unittest.TestCase):
    def test_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rows, _ = spacing.build(root)
            self.assertEqual(len(rows), 256)
            self.assertEqual({(r['size'], r['instructions'], r['prediction']) for r in rows}, {(108, 24, 29)})
            with self.assertRaises(ValueError):
                spacing.inspect((root/'linked.txt').read_text().replace('vpaddd', 'vpxor'), list(spacing.cases()))

    def test_grid(self):
        pairs = list(spacing.pairs())
        self.assertEqual(len(set(pairs)), 128)
        self.assertEqual(Counter(label for label, _, _ in pairs),
                         {'translate': 48, 'fix-add': 48, 'fix-mul': 32})
        grid = {(a, m) for a in range(2, 10, 2) for m in range(a+1, 10, 2)}
        for tail in (10, 12):
            self.assertEqual({c.slots[1:3] for c in spacing.cases() if c.slots[3] == tail}, grid)
        for label, a, b in pairs:
            self.assertEqual(a.offset, b.offset)
            self.assertEqual(a.slots[3:], b.slots[3:])
            self.assertEqual(spacing.reference(a, 17), spacing.reference(b, 17))
            for c in (a, b):
                self.assertFalse(c.branch)
                self.assertEqual((c.slots[0], c.slots[-1]), (1, 14))
                self.assertEqual(''.join(('AM'*8)[i] for i in c.slots), 'MAMAA')
            x, y = a.slots[1:3]
            u, v = b.slots[1:3]
            if label == 'translate':
                self.assertEqual(u-x, v-y)
                self.assertGreater(u, x)
            else:
                self.assertEqual(y-x, 1)
                self.assertGreater(v-u, 1)
                self.assertEqual((x == u, y == v), (label == 'fix-add', label == 'fix-mul'))

    def test_archive(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs/isolated-spacing-v1'
        if not root.is_dir():
            self.skipTest('spacing archive not installed')
        with self.assertRaisesRegex(ValueError, 'digest'):
            reader_results.replay(root)
        samples = reader_results.replay(root, spacing)
        self.assertEqual(sum(map(len, samples)), 3071)
        report = reader_results.report(samples, spacing)
        self.assertEqual(len(report['rows']), 32)
        self.assertEqual(Counter(r['contrast'] for r in report['rows']),
                         {'translate': 12, 'fix-add': 12, 'fix-mul': 8})
