import os
from pathlib import Path
import re
import struct
import tempfile
import unittest

import operands
import probes
import timed


class Operands(unittest.TestCase):
    def test_pairs(self):
        cases = list(operands.cases())
        self.assertEqual(len(cases), 64)
        other = {tuple(probes.body(k, s)[1]) for k, s in (*probes.cases(), *probes.interactions.cases())}
        for (kind, a), (second, b) in zip(cases[::2], cases[1::2]):
            self.assertEqual((kind, a[:-1]), (second, b[:-1]))
            left, right = (operands.body(kind, s)[1] for s in (a, b))
            self.assertTrue(other.isdisjoint((tuple(left), tuple(right))))
            self.assertNotEqual(left, right)
            self.assertEqual(len(left), len(right))
            if kind == 'carry':
                self.assertCountEqual(left, right)
                self.assertEqual(probes.reference(kind, a, timed.TRIPS), probes.reference(kind, b, timed.TRIPS))
            elif kind == 'division':
                changed = [i for i, (x, y) in enumerate(zip(left, right)) if x != y]
                self.assertEqual(changed, list(range(int(a[2] == 'divisor'), len(left), 6)))

    def test_partial_write_wrap_and_carry(self):
        for width in (8, 16):
            for clear in (False, True):
                state = [operands.MASK-10]
                x = state[0]
                for _ in range(17*4):
                    x = (0 if clear else x >> width << width) | (probes.SOURCE % (1 << width))
                    x = (x+probes.SOURCE) & operands.MASK
                operands.apply('partial', (width, 4, clear), 17, state, probes.SOURCE)
                self.assertEqual(state[0], x)
        for bit, carry in ((0, 1), (5, 0)):
            state = [operands.MASK, operands.MASK]
            operands.apply('carry', (bit, 1, True), 1, state, probes.SOURCE)
            self.assertEqual(state, [0, probes.SOURCE+carry-1])

    def test_signed_remainder_and_32_bit_zero_extension(self):
        for bits in (32, 64):
            spec = ('idiv', bits, 'dividend', 1, False)
            state = [0]*9
            operands.apply('division', spec, 1, state, probes.SOURCE)
            self.assertEqual(state[8], (1 << bits)-1763)
            self.assertEqual(state[2], state[8])
            self.assertEqual(state[3], (1 << bits)-4)
        for spec in [('div', 16, 'divisor', 1, True), ('idiv', 32, 'other', 1, False)]:
            with self.assertRaises(ValueError):
                operands.body('division', spec)
        with self.assertRaisesRegex(ValueError, 'unknown probe image'):
            probes.build(None, image='unknown')

    def test_linked_division_and_timed_outputs(self):
        with tempfile.TemporaryDirectory() as d, tempfile.TemporaryDirectory() as other:
            root = Path(d)
            report = probes.build(root, timed=True, image='operands')
            self.assertEqual(report, probes.build(Path(other), timed=True, image='operands'))
            self.assertIn('operands.py', report['hashes'])
            rows = report['cases']
            for a, b in zip(rows[::2], rows[1::2]):
                self.assertEqual(a['instructions'], b['instructions'])
                if a['kind'] != 'partial' or a['spec'][0] == 16:
                    self.assertEqual(a['size'], b['size'])
            text = (root/'linked.txt').read_text()
            for pattern, replacement in [(r'mov\s+r15,rdx', 'mov r15,rax'), (r'dec\s+r15', 'dec rdx'),
                                         (r'idiv\s+r9d', 'div r9d'), (r'\bcdq\b', 'nop')]:
                damaged, count = re.subn(pattern, replacement, text, count=1)
                self.assertEqual(count, 1)
                with self.assertRaisesRegex(ValueError, 'probe '):
                    probes.inspect(damaged, list(operands.cases()))
            cpu = min(os.sched_getaffinity(0))
            for i in (0, 15, 16, 31, 32, 47, 48, 63):
                case = rows[i]
                expected = probes.reference(case['kind'], case['spec'], timed.TRIPS)
                if case['kind'] == 'division':
                    self.assertEqual(struct.unpack_from('<Q', expected, 56)[0], 0)
                timed.observe(root/'probes', i, case, expected, cpu, None, True)
