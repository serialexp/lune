from collections import Counter
from itertools import combinations
from pathlib import Path
import tempfile
import unittest

import endpoints
import reader_results


class Endpoints(unittest.TestCase):
    def test_counterbalance(self):
        pairs = list(endpoints.pairs())
        self.assertEqual(len(set(pairs)), 128)
        self.assertEqual(Counter(label for label, _, _ in pairs), {
            'fast-pair': 8, 'late-control': 8, 'tail': 32, 'last': 32,
            'first': 32, 'head-block': 8, 'tail-block': 8})
        for (label, a, b), reverse in zip(pairs[::2], pairs[1::2], strict=True):
            self.assertEqual(reverse, (label, b, a))
            self.assertEqual(a.offset, b.offset)
            self.assertEqual(endpoints.reference(a, 17), endpoints.reference(b, 17))
            for c in (a, b):
                self.assertFalse(c.branch)
                self.assertEqual(c.chain, 'MAMAA')

    def test_moves(self):
        for label, x, y in endpoints.contrasts():
            delta = tuple(b-a for a, b in zip(x, y, strict=True))
            if label == 'first':
                self.assertIn(y[0], (3, 5, 7, 9))
                self.assertEqual(x[1:], y[1:])
            else:
                self.assertEqual(delta, {
                    'tail': (0, 0, 0, 2, 0), 'last': (0, 0, 0, 0, -2),
                    'head-block': (2, 2, 2, 0, 0), 'tail-block': (0, -2, -2, -2, -2),
                    'fast-pair': (0, 8, 8, 0, 0), 'late-control': (0, -8, 0, 0, 0),
                }[label])

    def test_image(self):
        with tempfile.TemporaryDirectory() as d:
            rows, _ = endpoints.build(Path(d))
            self.assertEqual(len(rows), 256)
            self.assertEqual({(r['size'], r['instructions'], r['prediction']) for r in rows}, {(108, 24, 29)})
            for x, y, ry, rx in zip(*(rows[i::4] for i in range(4)), strict=True):
                self.assertLess(x['address'], y['address'])
                self.assertLess(ry['address'], rx['address'])
                self.assertEqual((x['slots'], y['slots']), (rx['slots'], ry['slots']))

    def test_maximal_mul_to_add_distance(self):
        # In this stream the distance-nine hypothesis selects exactly the
        # two references. More placements here cannot test translation at nine.
        stream = 'AM'*8
        legal = [s for s in combinations(range(len(stream)), 5)
                 if ''.join(stream[i] for i in s) == 'MAMAA']
        self.assertEqual(len(legal), 126)
        extreme = {s for s in legal if max(s[1]-s[0], s[3]-s[2]) >= 9}
        self.assertEqual(extreme, {(1, 2, 3, 12, 14), (1, 10, 11, 12, 14)})

    def test_archive(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs/isolated-endpoints-v1'
        if not root.is_dir():
            self.skipTest('endpoint archive not installed')
        with self.assertRaisesRegex(ValueError, 'digest'):
            reader_results.replay(root)
        samples = reader_results.replay(root, endpoints)
        self.assertEqual(sum(map(len, samples)), 3071)
        rows = reader_results.report(samples, endpoints)['rows']
        self.assertEqual(len(rows), 32)
        reverse = {'A': 'B', 'B': 'A', 'tie': 'tie'}
        for ab, ba in zip(rows[::2], rows[1::2], strict=True):
            self.assertEqual((ab['first'], ab['second']), (ba['second'], ba['first']))
            self.assertEqual([reverse[p['faster']] for p in ab['placements']],
                             [p['faster'] for p in ba['placements']])
