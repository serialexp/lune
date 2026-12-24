from pathlib import Path
import tempfile
import unittest

import consumers as cp
import reader_results
import timed


class Consumers(unittest.TestCase):
    def test_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rows, _ = cp.build(root)
            self.assertEqual(len(rows), 256)
            self.assertEqual({r['instructions'] for r in rows}, {23})
            text = (root/'linked.txt').read_text()
            with self.assertRaises(ValueError):
                cp.inspect(text.replace('vpor', 'vpand'), list(cp.cases()))

    def test_isolated_edits(self):
        changes = {'shuffle-input': (3, 7), 'store-data': (4, 6), 'check-input': (14,),
                   'store-and-check': (4, 6, 14), 'redirect-first': (2,),
                   'redirect-second': (20,), 'redirect-both': (2, 20)}
        for cut, a, b in cp.pairs():
            original, altered = cp.body(a), cp.body(b)
            indices = tuple(i for i, (x, y) in enumerate(zip(original, altered, strict=True)) if x != y)
            self.assertEqual(indices, changes.get(cut, cp.PADDING.get(cut)))
            for i in cp.PADDING.get(cut, ()):
                self.assertIn(altered[i], cp.NOP.values())
                self.assertIn(original[i].split()[0], ('vmovq', 'vmovdqu', 'mov', 'cmp', 'jne', 'vptest'))
            if not cut.startswith('redirect'):
                self.assertEqual((original[2], original[20]), (altered[2], altered[20]))
        with self.assertRaises(ValueError):
            cp.body(cp.Case(0, True, 'unknown'))

    def test_reference_outputs_and_sentinels(self):
        initial = cp.interactions.initial()
        for c in cp.cases():
            payload = cp.reference(c, timed.TRIPS)
            page = payload[72:]
            self.assertEqual(page[2 if c.overlap else 66], 1)
            second = 194 if c.cut in ('redirect-second', 'redirect-both') else 2
            self.assertEqual(payload[:8], page[second:second+4][::-1]+bytes(4))
            if c.cut in ('all-output-stores', 'stores-and-checks'):
                self.assertEqual(page[512:], initial[512:])
            if c.cut in ('store-data', 'store-and-check', 'shuffle-input'):
                self.assertEqual(page[1026:1034], initial[256:264])
            if c.cut == 'redirect-first':
                self.assertEqual(page[1026:1034], initial[194:202])

    def test_contrasts(self):
        samples = [[(timed.TRIPS*2, timed.TRIPS)]*timed.MIN_PAIRS]*128
        report = reader_results.report(samples, cp)
        self.assertEqual(report['schema'], cp.NAME)
        self.assertEqual(len(report['rows']), 32)
        for row in report['rows']:
            self.assertEqual(row['first']['cut'], 'original')
            self.assertEqual(row['second']['cut'], row['contrast'])
            self.assertEqual(row['first']['overlap'], row['second']['overlap'])
            self.assertEqual([p['faster'] for p in row['placements']], ['B']*4)

    def test_archive_and_wrong_image(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs/isolated-consumers-v1'
        if not root.is_dir():
            self.skipTest('consumer archive not installed')
        with self.assertRaisesRegex(ValueError, 'digest'):
            reader_results.replay(root)
        self.assertEqual(sum(map(len, reader_results.replay(root, cp))), 3072)
