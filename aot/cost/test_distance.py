from collections import Counter
from dataclasses import replace
from pathlib import Path
import tempfile
import unittest

import distance
import reader_results


class Distance(unittest.TestCase):
    def test_contrasts(self):
        pairs = list(distance.pairs())
        self.assertEqual(len({(x, y) for _, x, y in pairs}), 128)
        for (label, a, b), reverse in zip(pairs[::2], pairs[1::2], strict=True):
            self.assertEqual(reverse, (label, b, a))
            self.assertEqual(a.offset, b.offset)
            self.assertEqual(distance.reference(a, 17), distance.reference(b, 17))
        for edge in (0, 2):
            sweeps = Counter()
            for label, x, y in distance.contrasts():
                if not label.startswith(f'edge-{edge}-'):
                    continue
                self.assertEqual(x[edge+1]-x[edge], 9)
                d = y[edge+1]-y[edge]
                changed = [i for i in range(5) if x[i] != y[i]]
                if '-fix-' in label:
                    axis = label.split('-')[-1]
                    self.assertEqual(changed, [edge+1 if axis == 'mul' else edge])
                    sweeps[axis, d] += 1
                else:
                    start = {'whole': 0, 'shift': edge, 'extend': edge+1, 'suffix': edge+2}[label.split('-')[-1]]
                    self.assertEqual(changed, list(range(start, edge+2 if label.endswith('shift') else 5)))
                    self.assertTrue(all(y[i]-x[i] == 2 for i in changed))
            self.assertEqual(sweeps, {(axis, d): 1 for axis in ('mul', 'add') for d in (7, 11)})

    def test_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rows, _ = distance.build(root)
            self.assertEqual(len(rows), 256)
            self.assertEqual({(r['size'], r['instructions'], r['prediction']) for r in rows}, {(118, 26, 29)})
            with self.assertRaises(ValueError):
                distance.inspect((root/'linked.txt').read_text().replace('vpmulld', 'vpaddd'), list(distance.cases()))
        for c in distance.cases():
            ops = distance.body(c)[3:21]
            self.assertEqual([op.split()[0] for op in ops], ['vpaddd', 'vpmulld']*9)
            self.assertEqual(tuple(i for i, op in enumerate(ops) if ' xmm1,' in op), c.slots)
        for slots in ((1, 2, 3, 12, 18), (1, 2, 3, 14, 12), (1, 2, 3, 12, 12)):
            with self.assertRaises(ValueError):
                distance.body(replace(c, slots=slots))

    def test_archive(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs/isolated-distance-v1'
        if not root.is_dir():
            self.skipTest('distance archive not installed')
        with self.assertRaisesRegex(ValueError, 'digest'):
            reader_results.replay(root)
        samples = reader_results.replay(root, distance)
        self.assertEqual(sum(map(len, samples)), 3070)
        rows = reader_results.report(samples, distance)['rows']
        self.assertEqual(len(rows), 32)
        self.assertEqual({p['faster'] for r in rows for p in r['placements']}, {'tie'})
        for ab, ba in zip(rows[::2], rows[1::2], strict=True):
            self.assertEqual((ab['first'], ab['second']), (ba['second'], ba['first']))
