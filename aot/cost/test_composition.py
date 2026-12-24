from pathlib import Path
import tempfile
import unittest

import composition as cp
import composition_results
import reader_results
import timed


class Composition(unittest.TestCase):
    def test_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rows, _ = cp.build(root)
            self.assertEqual(len(rows), 256)
            self.assertEqual({(r['size'], r['instructions']) for r in rows}, {(108, 24)})
            text = (root/'linked.txt').read_text()
            with self.assertRaises(ValueError):
                cp.inspect(text.replace('xmm1,xmm0,xmm7', 'xmm1,xmm3,xmm7'), list(cp.cases()))

    def test_fixed_stream_paths(self):
        for contrast, a, b in cp.pairs():
            self.assertEqual(a.branch, b.branch)
            self.assertEqual(a.offset, b.offset)
            self.assertEqual(cp.predict(a) == cp.predict(b), contrast in ('equal', 'order'))
            for c in (a, b):
                paths = {'xmm0': '', 'xmm3': None}
                for token, op in zip('AM'*8, cp.body(c)[3:19], strict=True):
                    name, args = op.split()
                    self.assertEqual(name, {'A': 'vpaddd', 'M': 'vpmulld'}[token])
                    dst, src, const = args.split(',')
                    self.assertEqual(const, 'xmm7')
                    paths[dst] = None if paths[src] is None else paths[src]+token
                self.assertEqual(paths['xmm1'], c.chain)
                self.assertIsNone(paths['xmm2'])
        for chain in ('', 'X', 'A'*9):
            with self.assertRaises(ValueError):
                cp.body(cp.Case(0, chain, True))

    def test_all_orders_and_branch_inputs(self):
        chains = {c.chain for c in cp.cases()}
        self.assertEqual(sum(s.count('A') == 3 and s.count('M') == 2 for s in chains), 10)
        for chain in chains:
            for byte in range(256):
                x = 0x05040300 + byte
                for op in chain:
                    x = (x+3 if op == 'A' else x*3) & 0xffffffff
                self.assertNotEqual(x, 0)

    def test_frozen_costs_and_weighting(self):
        samples = []
        for _, a, b in cp.pairs():
            def expected(c):
                return 17+4*c.branch+2*c.chain.count('A')+3*c.chain.count('M')
            samples.append([(expected(a)*timed.TRIPS, expected(b)*timed.TRIPS)]*timed.MIN_PAIRS)
        rows = reader_results.report(samples, cp)['rows']
        audit = composition_results.score(rows)
        self.assertEqual(audit['unique_placements'], 144)
        self.assertEqual(audit['max_ape'], 0)
        self.assertEqual(audit['outcomes']['branch-equal'], {'tie': 44})
        self.assertEqual(audit['outcomes']['nop-same-depth'], {'A': 12})
        self.assertEqual(audit['outcomes']['nop-order'], {'tie': 4})
        rows[0]['placements'][0]['a'] *= 2
        self.assertEqual(composition_results.score(rows)['max_ape'], 0)

    def test_replay(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs'
        if not (root/'isolated-composition-v1').is_dir():
            self.skipTest('composition archive not installed')
        result = composition_results.build(root)
        self.assertEqual(sum(p['pairs'] for r in result['rows'] for p in r['placements']), 3071)
        self.assertEqual(len(result['audit']['paths']), 36)
