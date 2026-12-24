import json
from pathlib import Path
import tempfile
import unittest

from dependencies import Operation, Slice, graph
import smallarray as sa


def sequence(*texts):
    return graph([sa.decode(i, b'', s) for i, s in enumerate(texts)], sa.SIZES)


def spans(result, space):
    return [(e['producer'], e['consumer'], e['distance'], e['start'], e['size'])
            for e in result['edges'] if e['space'] == space]


class Dependencies(unittest.TestCase):
    def test_youngest_byte_producers_and_wrap(self):
        result = sequence('mov rax,QWORD PTR [r8]', 'mov QWORD PTR [r8],rax',
                          'mov BYTE PTR [r8+0x2],cl', 'mov rdx,QWORD PTR [r8]')
        self.assertEqual(spans(result, 'checksum'), [
            (1, 0, 1, 0, 2), (2, 0, 1, 2, 1), (1, 0, 1, 3, 5),
            (1, 3, 0, 0, 2), (2, 3, 0, 2, 1), (1, 3, 0, 3, 5)])

    def test_partial_register_and_zero_extension(self):
        result = sequence('mov rax,QWORD PTR [rdi+0x3]', 'shl rax,0x8', 'mov al,cl',
                          'vmovq xmm0,rax', 'bswap eax', 'mul QWORD PTR [rip+0x10]')
        self.assertEqual(spans(result, 'rax'), [(0, 1, 0, 0, 8), (2, 3, 0, 0, 1),
            (1, 3, 0, 1, 7), (2, 4, 0, 0, 1), (1, 4, 0, 1, 3),
            (4, 5, 0, 0, 4), (4, 5, 0, 4, 4)])
        self.assertEqual(result['operations'][4]['writes'][1]['role'], 'zero')

    def test_independent_vector_lanes_and_flags(self):
        result = sequence('vmovdqu ymm0,YMMWORD PTR [rdi+0xa]',
                          'vmovq xmm1,QWORD PTR [rdi+0x2]', 'vpor ymm2,ymm1,ymm0',
                          'vptest ymm2,ymm2', 'jne 123', 'sub rdx,0x3', 'cmovb rdx,rax')
        self.assertEqual(spans(result, 'ymm1'), [(1, 2, 0, 0, 8), (1, 2, 0, 8, 24)])
        self.assertEqual(spans(result, 'ymm0'), [(0, 2, 0, 0, 32)])
        self.assertEqual(spans(result, 'zf'), [(3, 4, 0, 0, 1)])
        self.assertEqual(spans(result, 'cf'), [(5, 6, 0, 0, 1)])

    def test_divide_and_stack(self):
        result = sequence('call 10', 'xor edx,edx', 'div QWORD PTR [rip+0x8]',
                          'mov QWORD PTR [r8],rdx', 'ret')
        self.assertEqual(spans(result, 'rdx'), [(1, 2, 0, 0, 4), (1, 2, 0, 4, 4),
                                                (2, 3, 0, 0, 8)])
        self.assertEqual(spans(result, 'stack'), [(0, 4, 0, 0, 8)])
        self.assertEqual(spans(result, 'rsp'), [(4, 0, 1, 0, 8), (0, 4, 0, 0, 8)])

    def test_rejection(self):
        part = Slice('wire', 0, 1, 'result')
        with self.assertRaisesRegex(ValueError, 'overlapping'):
            graph([Operation(0, '', '', (), (part, part))], sa.SIZES)
        for text in ('mov rax,QWORD PTR [rdi+0x23]', 'cpuid', 'mov foo,rax'):
            with self.assertRaises(ValueError):
                sequence(text)
        self.assertEqual(len(sequence(*(['vzeroupper']*64))['operations']), 64)
        with self.assertRaises(ValueError):
            sequence(*(['vzeroupper']*65))
        with tempfile.TemporaryDirectory() as d:
            path = Path(d)/'linked.txt'
            path.write_bytes(b'drift')
            with self.assertRaisesRegex(ValueError, 'drift'):
                sa.trace(path, {'disassembly': '0'*64})

    def test_continuation_and_constant_address(self):
        listing = ('  10:\t48 0f af 05 10 00 00 \timul   rax,QWORD PTR [rip+0x10] # constant\n'
                   '  17:\t00 \n  18:\tc3 \tret\n')
        first, _ = sa.block(listing, 16, 'ret')
        self.assertEqual(first.encoding, '480faf0510000000')
        self.assertEqual(first.reads[-1].start, 40)
        with self.assertRaisesRegex(ValueError, 'continuation'):
            list(sa.block(listing.replace('17:', '16:'), 16, 'ret'))

    def test_known_images(self):
        root = Path(__file__).resolve().parents[3]/'codec-trial-runs/p0-v1'
        if not root.is_dir():
            self.skipTest('known listings not installed')
        traces = json.loads(json.dumps(sa.report(root)))['traces']
        self.assertEqual(len(traces), 15)
        for name, result in traces.items():
            ops = result['operations']
            self.assertEqual(len(ops) - result['body_range'][1], 4)
            self.assertEqual({v['space'] for v in result['invariants']},
                             {'wire', 'constants', 'r12', 'r13', 'r14', 'r15'})
            test, = [edge for edge in spans(result, 'zf') if ops[edge[0]]['text'].startswith('vptest ')]
            self.assertEqual(test[2], 0)
            self.assertTrue(ops[test[1]]['text'].startswith('jne '))
            checksum, = spans(result, 'checksum')
            self.assertEqual(checksum[2:], (1, 0, 8))
            self.assertEqual(ops[checksum[0]]['text'], 'mov QWORD PTR [r8],rdx')
            self.assertTrue(ops[checksum[1]]['text'].startswith('add '))
            self.assertEqual(len(spans(result, 'wire')), 0 if name.split('/')[-1] in
                             ('early', 'early-direct', 'early-clean-direct', 'register', 'rebuilt') else 2)
            self.check_sources(result)

    def check_sources(self, result):
        # Independent oracle: walk backwards from each byte over one period.
        ops = result['operations']
        actual = {}
        for edge in result['edges'] + result['invariants']:
            for b in range(edge['start'], edge['start'] + edge['size']):
                key = edge['consumer'], edge['input'], b
                self.assertNotIn(key, actual)
                actual[key] = edge.get('producer'), edge.get('output'), edge.get('distance')
        for i, op in enumerate(ops):
            for j, part in enumerate(op['reads']):
                for b in range(part['start'], part['start'] + part['size']):
                    expected = next(((k % len(ops), w, int(k < 0))
                        for k in range(i-1, i-len(ops)-1, -1)
                        for w, out in enumerate(ops[k]['writes'])
                        if out['space'] == part['space'] and out['start'] <= b < out['start']+out['size']),
                        (None, None, None))
                    self.assertEqual(actual.pop((i, j, b)), expected)
        self.assertFalse(actual)
