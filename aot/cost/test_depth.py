from dataclasses import fields
from pathlib import Path
import tempfile
import unittest

import depth
import reader_results
import timed


class Depth(unittest.TestCase):
    def test_linked_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rows, _ = depth.build(root)
            self.assertEqual(len(rows), 240)
            self.assertEqual({r['instructions'] for r in rows}, {24})
            self.assertEqual(len({r['size'] for r in rows}), 1)
            text = (root/'linked.txt').read_text()
            for old, new in [('vpshufb', 'vpxor'), ('66 90 ', '90 90 ')]:
                with self.assertRaises(ValueError):
                    depth.inspect(text.replace(old, new), list(depth.cases()))

    def test_paths(self):
        for contrast, a, b in depth.pairs():
            changed = [f.name for f in fields(a) if getattr(a, f.name) != getattr(b, f.name)]
            self.assertEqual(changed, ['dependent' if contrast == 'source' else 'branch'])
            for c in (a, b):
                ops = depth.body(c)
                self.assertEqual(ops[2], 'vmovq xmm0,QWORD PTR [rdi+0x2]')
                self.assertEqual(ops[-1], 'movbe eax,DWORD PTR [rdi+0x2]')
                self.assertEqual(ops[-2], 'je reject' if c.branch else '66 90')
                paths = {'xmm0': (True, 0), 'xmm3': (False, 0)}
                for op in ops[3:19]:
                    dst, src, mask = op.removeprefix('vpshufb ').split(',')
                    self.assertEqual(mask, 'xmm7')
                    loaded, length = paths[src]
                    paths[dst] = loaded, length+1
                test, other = ops[19].removeprefix('vptest ').split(',')
                self.assertEqual(test, other)
                self.assertEqual(paths[test], (c.dependent, c.depth))
        with self.assertRaises(ValueError):
            depth.body(depth.Case(0, 17, True, True))

    def test_reference_permutation(self):
        for c in depth.cases():
            page = depth.reference(c, timed.TRIPS)[72:]
            start = 2 if c.dependent else 256
            vector = list(page[start:start+8]) + [0]*8
            for _ in range(c.depth):
                vector = [vector[i//8*8+(i+1)%8] for i in range(16)]
            self.assertEqual(page[512:528], bytes(vector))
            self.assertTrue(any(vector))

    def test_report_coverage(self):
        samples = [[(2*timed.TRIPS, timed.TRIPS)]*timed.MIN_PAIRS]*120
        result = reader_results.report(samples, depth)
        self.assertEqual(result['schema'], depth.NAME)
        self.assertEqual(len(result['rows']), 30)
        for d in (0, 1, 2, 4, 8, 16):
            rows = [r for r in result['rows'] if r['first']['depth'] == d]
            self.assertEqual({(r['contrast'], r['first']['overlap'], r['first']['branch']) for r in rows},
                             {('source', o, b) for o in (False, True) for b in (False, True)} |
                             {('branch', True, True)})

    def test_archive(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs/isolated-depth-v1'
        if not root.is_dir():
            self.skipTest('depth archive not installed')
        with self.assertRaisesRegex(ValueError, 'digest'):
            reader_results.replay(root)
        self.assertEqual(sum(map(len, reader_results.replay(root, depth))), 2880)
