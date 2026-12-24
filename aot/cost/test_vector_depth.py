from pathlib import Path
import tempfile
import unittest

import reader_results
import timed
import vector_depth as vd
import vector_results


class VectorDepth(unittest.TestCase):
    def test_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rows, _ = vd.build(root)
            self.assertEqual(len(rows), 256)
            self.assertEqual({r['size'] for r in rows if not r['serial']}, {108})
            text = (root/'linked.txt').read_text()
            with self.assertRaises(ValueError):
                vd.inspect(text.replace('vpmulld', 'vpaddd'), list(vd.cases()))

    def test_all_branch_inputs_nonzero(self):
        for op in vd.OPS:
            for d in vd.depth.DEPTHS:
                for byte in range(256):
                    src = bytes([byte, 3, 4, 5, 6, 7, 8, 9])+bytes(8)
                    self.assertTrue(any(vd.apply(op, src, d)))

    def test_chain_shapes(self):
        for contrast, a, b in vd.pairs():
            for c in (a, b):
                ops = vd.body(c)
                if contrast == 'serial':
                    self.assertEqual(ops, [f'{c.op} xmm1,xmm1,xmm7']*c.depth)
                    continue
                paths = {'xmm0': (True, 0), 'xmm3': (False, 0)}
                self.assertEqual(len(ops), 22)
                for op in ops[3:19]:
                    dst, src, mask = op.removeprefix(c.op+' ').split(',')
                    self.assertEqual(mask, 'xmm7')
                    dependent, length = paths[src]
                    paths[dst] = dependent, length+1
                tested, other = ops[19].removeprefix('vptest ').split(',')
                self.assertEqual(tested, other)
                self.assertEqual(paths[tested], (c.dependent, c.depth))
            if contrast == 'branch':
                self.assertEqual(vd.body(a)[:20], vd.body(b)[:20])
        for c in (vd.Case(0, 'vpxor', 32), vd.Case(0, 'unknown', 0), vd.Case(0, 'vpaddd', 16, serial=True)):
            with self.assertRaises(ValueError):
                vd.body(c)

    def test_closed_form(self):
        data = bytes(range(16))
        for op in vd.OPS:
            result = data
            for n in range(65):
                self.assertEqual(vd.apply(op, data, n), result)
                result = vd.apply(op, result, 1)

    def test_slope_and_non_linearity(self):
        samples = []
        for contrast, a, b in vd.pairs():
            if contrast == 'serial':
                x, y = 48, 96
            elif contrast == 'source':
                x, y = 68, 16
            else:
                x, y = 20+3*a.depth, 16+3*a.depth+(a.depth == 4)
            samples.append([(x*timed.TRIPS, y*timed.TRIPS)]*timed.MIN_PAIRS)
        rows = reader_results.report(samples, vd)['rows']
        curves = vector_results.analyze(rows)
        for curve in curves.values():
            self.assertEqual(curve['serial16'], curve['serial32'])
            self.assertEqual(curve['branch']['slope_over_lag'], 1)
            self.assertEqual(curve['nop']['max_line_error'], 1)
            self.assertEqual(curve['branch_deltas'], [4, 4, 4, 3, 4, 4])
        with self.assertRaises(ValueError):
            vector_results.analyze(rows[1:])

    def test_archive(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs/isolated-vector-depth-v1'
        if not root.is_dir():
            self.skipTest('vector depth archive not installed')
        with self.assertRaisesRegex(ValueError, 'digest'):
            reader_results.replay(root, vd.depth)
        samples = reader_results.replay(root, vd)
        self.assertEqual(sum(map(len, samples)), 3072)
        rows = reader_results.report(samples, vd)['rows']
        self.assertEqual(set(vector_results.analyze(rows)), set(vd.OPS))
