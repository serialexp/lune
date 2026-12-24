from pathlib import Path
import tempfile
import unittest

import interior
import reader_results
import slot_paths


class Interior(unittest.TestCase):
    def test_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rows, _ = interior.build(root)
            self.assertEqual(len(rows), 256)
            self.assertEqual({(r['size'], r['instructions']) for r in rows}, {(108, 24)})
            with self.assertRaises(ValueError):
                interior.inspect((root/'linked.txt').read_text().replace('vpaddd', 'vpmulld'), list(interior.cases()))

    def test_single_move(self):
        seen = set()
        for label, a, b in interior.pairs():
            self.assertNotIn((a, b), seen)
            seen.add((a, b))
            self.assertEqual((a.chain, a.branch, a.offset), (b.chain, b.branch, b.offset))
            index, = [i for i in range(5) if a.slots[i] != b.slots[i]]
            self.assertIn(index, (1, 2, 3))
            self.assertLess(a.slots[index], b.slots[index])
            first, second = interior.body(a), interior.body(b)
            self.assertEqual([i for i, (x, y) in enumerate(zip(first, second, strict=True)) if x != y],
                             [3+a.slots[index], 3+b.slots[index]])
            self.assertEqual(interior.reference(a, 17), interior.reference(b, 17))
        self.assertEqual(len(seen), 128)

    def test_full_range(self):
        for chain in interior.CHAINS:
            _, early, late = next(r for r in slot_paths.contrasts(chain) if r[0] == 'interior')
            current = early
            for index in (3, 2, 1):
                rows = [(a, b) for i, a, b in interior.sweep(chain) if i == index]
                self.assertEqual({a for a, b in rows}, {current})
                expected = [j for j in range(current[index-1]+1, current[index+1])
                            if interior.STREAM[j] == chain[index]]
                self.assertEqual([current[index]]+[b[index] for a, b in rows], expected)
                current = rows[-1][1]
            self.assertEqual(current, late)
        with self.assertRaises(ValueError):
            list(interior.sweep('MMMM'))

    def test_branch_controls(self):
        controls = [(label, a, b) for label, a, b in interior.pairs() if a.branch]
        self.assertEqual(len(controls), 24)
        for label, a, b in controls:
            index = int(label[-1])
            self.assertGreaterEqual(b.slots[index]+2, b.slots[index+1])
            self.assertLessEqual(a.slots[index]-2, a.slots[index-1])

    def test_archive(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs/isolated-interior-v1'
        if not root.is_dir():
            self.skipTest('interior archive not installed')
        with self.assertRaisesRegex(ValueError, 'digest'):
            reader_results.replay(root, slot_paths)
        samples = reader_results.replay(root, interior)
        self.assertEqual(sum(map(len, samples)), 3072)
        report = reader_results.report(samples, interior)
        self.assertEqual(len(report['rows']), 32)
        for row in report['rows']:
            self.assertEqual([p['offset'] for p in row['placements']], [0, 16, 32, 48])
