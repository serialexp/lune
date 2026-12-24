import unittest

import interactions as ix
import probes
import readiness
import timed


class Readiness(unittest.TestCase):
    def test_only_selected_operand_waits(self):
        for kind, spec in readiness.cases():
            if kind != 'readiness':
                continue
            operand, delta, depth, delayed = spec
            _, ops = probes.body(kind, spec)
            self.assertEqual(ops[:depth+3], ['mov r8,rax'] + ['imul r8,rcx']*depth +
                             ['sub r8,rax', 'and r8,0x7'])
            adjust = 'r8' if delayed else 'r9'
            tail = ops[depth+3:]
            self.assertEqual(sum(adjust in op for op in tail), 1)
            if operand == 'store_data':
                self.assertEqual(tail[0], f'lea r10,[rax+{adjust}*1]')
                self.assertTrue(tail[1].endswith(',r10'))
            else:
                self.assertIn(adjust, tail[0 if operand == 'store_address' else 1])
            self.assertIn(f'{1536+delta:#x}', tail[-1])
            self.assertEqual(pow(probes.SOURCE, depth, 8), 1)

    def test_shift_and_alias(self):
        page = ix.initial()
        for delta in (0, 1, 128):
            spec = ('store_data', delta, 12, True)
            data = probes.reference('readiness', spec, timed.TRIPS)
            final = {0: bytes.fromhex('91 70 60 50 40 30 20 10'), 1: page[1544:1545]*8,
                     128: page[1664:1672]}[delta]
            self.assertEqual(data[16:24], final)
            self.assertEqual(data[64:72], final)
            self.assertEqual(data[72+1536:72+1544], final)
        for delta in (4032, 4096):
            data = probes.reference('alias', (12, delta), 2)
            load = 1536+delta
            self.assertEqual(data[64:72], page[load:load+8])
            self.assertEqual(data[72+1536:72+1544], page[load:load+8])
            self.assertEqual(load%4096 == 1536, delta == 4096)

    def test_pressure_fanout(self):
        for kind, spec in readiness.cases():
            if kind != 'pressure':
                continue
            unit, n, delayed = spec
            _, ops = probes.body(kind, spec)
            self.assertEqual(ops[:17], ['imul r8,rcx']*16 + ['and r8,0xf'])
            src = 'r8' if delayed else 'r9'
            if unit == 'vector':
                self.assertEqual(ops[17], f'vmovq xmm0,{src}')
                src = 'xmm0'
            self.assertEqual(len(ops), 17+n+(unit == 'vector'))
            self.assertTrue(all(src in op for op in ops[-n:]))
            if unit == 'load':
                self.assertEqual(len(set(ops[-n:])), n)
                self.assertIn(f'{1536+8*(n-1):#x}', ops[-1])

    def test_reject_out_of_domain(self):
        for kind, spec in [('alias', (12, 8192)), ('readiness', ('load_address', -1, 2, True)),
                           ('readiness', ('store_data', 1, 3, False)), ('pressure', ('load', 129, True))]:
            with self.assertRaises(ValueError):
                probes.body(kind, spec)
        for kind, spec in [('pressure', ('load', 128, True)), ('alias', (2, 4096))]:
            with self.assertRaises(ValueError):
                ix.reference(kind, spec, 1, [0]*9, 2)
