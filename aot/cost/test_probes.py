from collections import Counter
from pathlib import Path
import tempfile
import unittest

import probes


class PublicProbes(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as d:
            cls.report = probes.build(Path(d))
            cls.text = (Path(d)/'linked.txt').read_text()

    def test_dispatch_swap(self):
        labels = '1000 <probe0>:\n2000 <probe1>:'
        with self.assertRaisesRegex(ValueError, 'dispatch'):
            probes.check_dispatch(labels, bytes.fromhex('00200000000000000010000000000000'), 2)

    def test_operands_and_offsets(self):
        for row in self.report['cases']:
            _, _, offset, arm = row['spec']
            if row['kind'] == 'forward':
                offset = 0
            elif row['kind'] == 'front':
                offset += arm
            self.assertEqual(row['address']%64, offset)
        self.assertEqual(probes.body('port', ('imul', 2, 0, 2))[1], ['imul r8,rcx', 'imul r9,rcx']*2)
        self.assertEqual(probes.body('latency', ('ror', 8, 0, 2))[1], ['ror r8,0x7', 'ror r9,0x7']*4)
        self.assertEqual(probes.body('front', ('xor', 8, 0, 0))[1],
                         [f'xor r{i},rcx' for i in range(15, 7, -1)])
        self.assertEqual(probes.body('forward', ((1, 8, -2), 2, 0, 128))[1],
                         ['mov BYTE PTR [rdi+0x100],al', 'add r8,rcx', 'add r9,rcx',
                          'mov rax,QWORD PTR [rdi+0x17e]'])

    def test_reproducible_link(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(self.report, probes.build(Path(d)))

    def test_all_public_pairs(self):
        rows = self.report['cases']
        self.assertEqual(Counter(r['kind'] for r in rows), dict.fromkeys(probes.split.AXES, 64))
        for a, b in zip(rows[::2], rows[1::2]):
            self.assertEqual(a['spec'][:-1], b['spec'][:-1])
            self.assertEqual((b['address']-a['address'])%64, 7 if a['kind'] == 'front' else 0)
            if a['kind'] == 'port':
                self.assertEqual(b['instructions']-2, 2*(a['instructions']-2))
            else:
                self.assertEqual(a['instructions'], b['instructions'])

    def test_disassembly_rejects_bad_operand_and_placement(self):
        entry = next(probes.cases())
        self.assertEqual(entry, ('port', ('add', 2, 0, 1)))
        with self.assertRaisesRegex(ValueError, 'probe 0'):
            probes.inspect(self.text, [('port', ('xor', 2, 0, 1))])
        with self.assertRaisesRegex(ValueError, 'bad placement'):
            probes.inspect(self.text, [('port', ('add', 2, 1, 1))])

    def test_partial_overlap_recurrence(self):
        spec = ((1, 8, -2), 0, 0, 0)
        first = probes.reference('forward', spec, 1)
        second = probes.reference('forward', spec, 2)
        self.assertEqual(first[64:72], bytes.fromhex('a5 a5 91 a5 a5 a5 a5 a5'))
        self.assertEqual(second[64:72], b'\xa5'*8)
        self.assertEqual(first[72+256], 0x91)
        self.assertEqual(second[72+256], 0xa5)
