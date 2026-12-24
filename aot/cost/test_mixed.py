from collections import Counter
from pathlib import Path
import struct

import mixed
import smallarray
import timed
import tempfile
import unittest

import mixed_probes as mp


class Mixed(unittest.TestCase):
    def test_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rows, _ = mp.build(root)
            self.assertEqual(len(rows), 64)
            text = (root/'linked.txt').read_text()
            with self.assertRaises(ValueError):
                mp.inspect(text.replace(' <magic>', ' <wrong>', 1), list(mp.cases()))
    def test_reference_wrap_and_control(self):
        for n in (1, 255, 256, 257, 1001, timed.TRIPS):
            total = sum((i & 255) << 24 for i in range(1, n+1)) % mp.MOD
            for kind in mp.CHAINS:
                for linked in (True, False):
                    data = mp.reference((kind, 0, 0, linked), n)
                    self.assertEqual(struct.unpack_from('<Q', data, 72+512)[0], total if linked else 0)
                    untouched = mp.interactions.initial()[640:648]
                    self.assertEqual(data[72+640:72+648], untouched if linked else struct.pack('<Q', 1 << 24))

    def test_path_structure(self):
        for kind, chain in mp.CHAINS.items():
            texts = [*chain, 'mov QWORD PTR [r8],rdx']
            ops = []
            for text in texts:
                pc = 0x400000
                text = text.replace('magic', '0x88820').replace('modulus', '0x88828')
                ops.append(smallarray.decode(pc, b'', text))
            # Exercise the serialized schema used by the adapter.
            graph = smallarray.graph(ops, smallarray.SIZES)
            name, indices = mixed.recurrence(graph)
            self.assertEqual(name, kind)
            self.assertEqual([texts[i].split()[0] for i in indices], {
                'product': ['add', 'imul', 'mul', 'mov'], 'divide': ['add', 'div', 'mov'],
                'conditional': ['add', 'mov', 'sub', 'cmovb', 'mov']}[kind])
            graph['edges'] = [e for e in graph['edges'] if e['consumer'] != indices[-1]]
            with self.assertRaises(ValueError):
                mixed.recurrence(graph)

    def test_no_price_for_separated_reads(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs'
        if not (root/'isolated-mixed-v1/summary.json').exists():
            self.skipTest('mixed archive not installed')
        result = mixed.build(root)
        traces = result['traces'].values()
        self.assertEqual(Counter(t['reduction'] for t in traces),
                         {'product': 6, 'divide': 5, 'conditional': 4})
        self.assertEqual(Counter(tuple(r['gap'] for r in t['wire_reads']) for t in traces),
                         {(0, 18): 10, (): 5})
        self.assertTrue(all(t['full_cycles'] is None for t in traces))
        self.assertEqual(sum(p['pairs'] for obs in result['observations'].values()
                             for p in obs['placements']), 768)

    def test_pair_units_and_minimum(self):
        pairs = [(timed.TRIPS*3, timed.TRIPS*2)]*timed.MIN_PAIRS
        result = mixed.observations([pairs]*32)['product']
        self.assertEqual(result['linked']['center'], 3)
        self.assertEqual(result['control']['center'], 2)
        self.assertEqual(result['placements'][0]['ci95'], (1.5, 1.5))
        with self.assertRaises(ValueError):
            mixed.observations([pairs[1:]]*32)
