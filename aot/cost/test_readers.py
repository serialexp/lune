from dataclasses import fields
from pathlib import Path
import tempfile
import unittest

import reader_results
import readers
import timed


class Readers(unittest.TestCase):
    def test_linked_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rows, _ = readers.build(root)
            self.assertEqual(len(rows), 256)
            for a, b in zip(rows[::2], rows[1::2]):
                self.assertEqual(a['size'], b['size'])
            with self.assertRaises(ValueError):
                readers.inspect((root/'linked.txt').read_text().replace('movbe', 'mov'), list(readers.cases()))

    def test_matched_changes_and_spacing(self):
        for contrast, a, b in readers.pairs():
            changes = [f.name for f in fields(a) if getattr(a, f.name) != getattr(b, f.name)]
            self.assertEqual(changes, [{'spacing': 'late', 'overlap': 'overlap', 'readiness': 'delay'}[contrast]])
            if contrast == 'spacing':
                self.assertCountEqual(readers.body(a), readers.body(b))
            for c in (a, b):
                ops = readers.body(c)
                store, = [i for i, op in enumerate(ops) if op.startswith('mov BYTE')]
                load, = [i for i, op in enumerate(ops) if op.startswith('movbe')]
                self.assertEqual(load-store-1, 18 if c.late else 1)
                self.assertEqual(ops[store+1].split(',')[1].split()[0],
                                 {8: 'QWORD', 16: 'XMMWORD', 32: 'YMMWORD'}[c.width])
        with self.assertRaises(ValueError):
            readers.body(readers.Case(0, 8, 'adds', delay='data'))

    def test_ready_and_delayed_addresses(self):
        for delay in ('data', 'store', 'second'):
            ops = readers.body(readers.Case(0, 8, 'shuffle', delay=delay))
            self.assertEqual(ops.count('imul r8,r11'), 4)
            for n in (1, 17, 255, 256, timed.TRIPS):
                self.assertEqual((n*3**4-n) & 7, 0)
            consumers = [op.split()[0] for op in ops if '+r8*1' in op]
            self.assertEqual(consumers, [{'data': 'lea', 'store': 'mov', 'second': 'movbe'}[delay]])

    def test_report_preserves_contrasts(self):
        pairs = [(2*timed.TRIPS, timed.TRIPS)]*timed.MIN_PAIRS
        rows = reader_results.report([pairs]*128)['rows']
        self.assertEqual(len(rows), 32)
        for row in rows:
            self.assertEqual((row['a'], row['b']), (2, 1))
            self.assertEqual([p['faster'] for p in row['placements']], ['B']*4)
            self.assertNotEqual(row['first'], row['second'])
        for bad in (pairs[1:], [(1, 0)]*timed.MIN_PAIRS):
            with self.assertRaises(ValueError):
                reader_results.compare(bad)
        with self.assertRaises(ValueError):
            reader_results.report([pairs]*127)

    def test_archive(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs/isolated-readers-v1'
        if not root.is_dir():
            self.skipTest('reader archive not installed')
        samples = reader_results.replay(root)
        self.assertEqual(sum(map(len, samples)), 3072)
        self.assertEqual(len(reader_results.report(samples)['rows']), 32)
