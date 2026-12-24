from dataclasses import replace
from itertools import product
from pathlib import Path
import tempfile
import unittest

import crossed
import crossed_results
import reader_results
import distance
import interventions


class Crossed(unittest.TestCase):
    def test_grid(self):
        self.assertEqual({c.slots[2:4] for c in crossed.cases()}, set(product((3, 5, 7), (10, 12, 14))))
        for label, a, b, _ in crossed.contrasts():
            if label == 'translate':
                self.assertEqual((a[1]-a[0], b[1]-b[0]), (7, 7))
            if label.startswith('move-'):
                self.assertEqual((b[0]-a[0], b[1]-a[1]), (2, 0) if label == 'move-mul' else (0, 2))

    def test_matched(self):
        for image in (crossed, interventions):
            pairs = list(image.pairs())
            self.assertEqual(len({(a, b) for _, a, b in pairs}), 128)
            for (label, a, b), reverse in zip(pairs[::2], pairs[1::2], strict=True):
                self.assertEqual(reverse, (label, b, a))
                self.assertEqual(replace(a, slots=b.slots), b)
                self.assertEqual(image.reference(a, 17), image.reference(b, 17))
                self.assertEqual([op.split()[0] for op in image.body(a)], [op.split()[0] for op in image.body(b)])
                if a.mode == 'base':
                    self.assertEqual(image.body(a), distance.body(a))
        with self.assertRaises(ValueError):
            crossed.body(replace(a, mode='other'))

    def test_images(self):
        for image in (crossed, interventions):
            with tempfile.TemporaryDirectory() as d:
                root = Path(d)
                rows, _ = image.build(root)
                self.assertEqual(len(rows), 256)
                self.assertEqual({(r['size'], r['instructions']) for r in rows}, {(118, 26)})
                with self.assertRaises(ValueError):
                    image.inspect((root/'linked.txt').read_text().replace('vpaddd', 'vpxor'), list(image.cases()))

    def test_reverse_decisions(self):
        a, b = (dict(mode='base', slots=(i,)) for i in (3, 7))
        ab = dict(first=a, second=b, contrast='translate', placements=[dict(a=10, b=12, faster='A')])
        ba = dict(first=b, second=a, contrast='translate', placements=[dict(a=13, b=10, faster='B')])
        summary = crossed_results.summarize([ab, ba])
        row, = summary['contrasts']
        self.assertEqual(row['second_minus_first'], [2, 3])
        self.assertEqual(row['decisions'], dict(first=2, second=0, tie=0))
        self.assertEqual([c['median'] for c in summary['cells']], [10, 12.5])
        with self.assertRaises(ValueError):
            crossed_results.summarize([ab, ab])

    def test_archives(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs/isolated-crossed-v1'
        if not root.is_dir():
            self.skipTest('crossed archives not installed')
        for image, cells in ((crossed, 9), (interventions, 24)):
            samples = reader_results.replay(root/image.NAME, image)
            self.assertEqual(sum(map(len, samples)), 3072)
            summary = reader_results.report(samples, image)['counterbalanced']
            self.assertEqual(len(summary['cells']), cells)
            self.assertEqual(len(summary['contrasts']), 16)
            self.assertEqual(sum(c['copies'] for c in summary['cells']), 256)
            self.assertTrue(all(sum(c['decisions'].values()) == 8 for c in summary['contrasts']))
