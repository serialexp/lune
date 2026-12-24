from pathlib import Path
import tempfile
import unittest

import composition
import reader_results
import timed
import slot_paths as sp


class SlotPaths(unittest.TestCase):
    def test_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rows, _ = sp.build(root)
            self.assertEqual(len(rows), 256)
            self.assertEqual({(r['size'], r['instructions']) for r in rows}, {(108, 24)})
            text = (root/'linked.txt').read_text()
            with self.assertRaises(ValueError):
                sp.inspect(text.replace('xmm1,xmm0,xmm7', 'xmm1,xmm3,xmm7'), list(sp.cases()))

    def test_only_selected_slots_move(self):
        for contrast, a, b in sp.pairs():
            self.assertEqual((a.chain, a.branch, a.offset), (b.chain, b.branch, b.offset))
            self.assertEqual(sp.predict(a), 33 if a.branch else 29)
            if contrast == 'whole':
                self.assertEqual(sp.body(a), composition.body(a))
            moved = [i for i, (x, y) in enumerate(zip(a.slots, b.slots, strict=True)) if x != y]
            last = len(a.chain)-1
            self.assertEqual(moved, {'first': [0], 'last': [last], 'interior': list(range(1, last)),
                                     'whole': list(range(last+1))}[contrast])
            for c in (a, b):
                paths = {'xmm0': '', 'xmm3': None}
                for token, op in zip('AM'*8, sp.body(c)[3:19], strict=True):
                    name, operands = op.split()
                    self.assertEqual(name, sp.OPS[token])
                    dst, src, const = operands.split(',')
                    self.assertEqual(const, 'xmm7')
                    paths[dst] = None if paths[src] is None else paths[src]+token
                self.assertEqual(paths['xmm1'], c.chain)
                self.assertIsNone(paths['xmm2'])

    def test_malformed_paths(self):
        for slots in [(), (1, 3, 5, 17), (-1, 1, 3, 5), (1, 1, 3, 5), (1, 5, 3, 7), (0, 3, 5, 7)]:
            with self.assertRaises(ValueError):
                sp.body(sp.Case(0, 'MMMM', True, slots))

    def test_pairs_and_outputs(self):
        for chain in sp.CHAINS:
            last, interior, first, whole = sp.contrasts(chain)
            self.assertEqual((last[1], last[2], interior[2], first[2]),
                             (whole[1], interior[1], first[1], whole[2]))
        for _, a, b in sp.pairs():
            self.assertEqual(sp.reference(a, timed.TRIPS), sp.reference(b, timed.TRIPS))

    def test_report(self):
        samples = [[(timed.TRIPS, timed.TRIPS)]*timed.MIN_PAIRS]*128
        report = reader_results.report(samples, sp)
        self.assertEqual(len(report['rows']), 32)
        for row in report['rows']:
            self.assertEqual(row['first']['chain'], row['second']['chain'])
            self.assertNotEqual(row['first']['slots'], row['second']['slots'])
            self.assertEqual([p['faster'] for p in row['placements']], ['tie']*4)

    def test_archive(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs/isolated-slot-paths-v1'
        if not root.is_dir():
            self.skipTest('slot archive not installed')
        with self.assertRaisesRegex(ValueError, 'digest'):
            reader_results.replay(root, composition)
        samples = reader_results.replay(root, sp)
        self.assertEqual(sum(map(len, samples)), 3072)
