from dataclasses import replace
from pathlib import Path
from hashlib import sha256
import json
import struct
import subprocess
import tempfile
import unittest

import packed_ir as ir
import packed_vectors as vectors
from packed_lower import covers, plans, reductions
from packed_x64 import emit
from qualify import HERE, trial


class Semantics(unittest.TestCase):
    def test_known_answer_and_exit(self):
        program = ir.round_trip(2, slot=1)
        wire = bytearray.fromhex('0002 00020304 ffffffff')
        values, out = [0, 0], bytearray(10)
        self.assertEqual(ir.execute(program, wire, values, out, 257, 1_000_000_006),
                         (True, 0xfffffffe % 1_000_000_007))
        self.assertEqual(values, [16909060, 0xffffffff])
        self.assertEqual(wire, out)
        wire[1] = 1
        self.assertEqual(ir.execute(program, wire, values, out, 256, 9), (False, 9))
        self.assertEqual(out, bytearray.fromhex('0002 00020304 ffffffff'))

    def test_entry_rejection_before_writes(self):
        for size in (0, 1, 5, 6, 7):
            wire = bytearray(size)
            with self.assertRaises(ValueError):
                ir.execute(ir.round_trip(1), wire, [0], wire if size == 6 else bytearray(6), 1, 0)
            self.assertEqual(wire, bytearray(size))

    def test_effects(self):
        p = ir.round_trip(2)
        ops = p.operations
        for invalid in (replace(p, disjoint=False), replace(p, operations=ops[:-1]),
                        replace(p, operations=ops[:1]+ops[2:]),
                        replace(p, operations=ops[:-2]+(ir.RequireEqual(9), ops[-1])),
                        replace(p, operations=ops[:-2]+ops[-2:][::-1]),
                        replace(p, operations=ops[:2]+(ops[1],)+ops[3:])):
            with self.assertRaises(ValueError):
                list(plans(invalid))
        permuted = replace(p, operations=ops[:4]+(ir.Encode(1, 2), ir.Encode(0, 6))+ops[6:])
        permuted.validate()
        with self.assertRaisesRegex(ValueError, 'permuted'):
            list(plans(permuted))

    def test_mahina(self):
        cli = HERE.parents[1]/'zig-out/bin/mahina'
        if not cli.is_file():
            self.skipTest('build Mahina for source comparison')
        p = ir.round_trip()
        wire = bytearray(struct.pack('>H10I', 10, *range(1, 11)))
        values, out, checksum = [0]*10, bytearray(42), 0
        for left in range(257, 0, -1):
            ok, checksum = ir.execute(p, wire, values, out, left, checksum)
            self.assertTrue(ok)
        output = subprocess.check_output([cli, HERE.parents[1]/'bench/small_array.lua', '257'])
        self.assertEqual(checksum, int(output))


class Lowering(unittest.TestCase):
    def test_cover_proof(self):
        for n in range(1, 17):
            layouts = list(covers(n*4))
            self.assertTrue(layouts)
            for layout in layouts:
                self.assertEqual({i for start, width in layout for i in range(start, start+width)}, set(range(4*n)))
                self.assertTrue(all(start%4 == 0 for start, _ in layout))
            for plan in plans(ir.round_trip(n)):
                if plan.rebuild:
                    self.assertGreaterEqual(n, 3)
                    self.assertEqual(plan.blocks[0], (0, 8))
        for n in (0, 17, 65536):
            with self.assertRaises(ValueError):
                list(plans(ir.round_trip(n)))
        self.assertFalse(any(p.rebuild for p in plans(ir.round_trip(10, offset=3))))

    def test_reduction_ranges(self):
        for p in (2, 3, 17, 1000000007, 2**31, 2**32-1):
            methods = dict(reductions(p))
            self.assertIn('divide', methods)
            for method, m in methods.items():
                if method != 'divide':
                    for x in (0, p-1, p, 2**32-1, 2**32-1+(p-1 if method == 'direct' else 0)):
                        self.assertEqual(((x*m % (1 << 64))*p) >> 64, x%p)
        self.assertEqual(set(dict(reductions(2**32-1))), {'divide'})

    def test_allocator(self):
        p = next(p for p in plans(ir.round_trip()) if p.mask == 'reg')
        ops = list(vectors.select(p))
        code = list(vectors.allocate(ops, 4))
        self.assertIn('vpxor %xmm0, %xmm1, %xmm2', code)
        self.assertIn('vpor %ymm1, %ymm2, %ymm2', code)
        self.assertEqual(code[-1], 'vptest %ymm2, %ymm2')
        with self.assertRaisesRegex(ValueError, 'spill'):
            list(vectors.allocate(ops, 3))
        with self.assertRaisesRegex(ValueError, 'undefined'):
            list(vectors.allocate(ops[1:]))

    def test_pre_ir_source_parity(self):
        # Hash the entire original generated domain, not just the shortlist.
        rows = sorted((p.key, sha256(emit(p).encode()).hexdigest()) for p in plans(ir.round_trip()))
        self.assertEqual(len(rows), 48)
        self.assertEqual(sha256(json.dumps(rows).encode()).hexdigest(), 'a174ab471de8eaddd26619d0d31bbd0f2adf8faac8c4faa76ac2fbd5904998ec')

    def test_other_native_shapes(self):
        # Separate ABI fixture: the original ten-word judge cannot safely
        # call a different specialization. Expected buffers come from the IR.
        for count, offset, slot, modulus in ((1, 5, 0, 17), (3, 2, 0, 97), (16, 63, 14, 2**32-1)):
            p = ir.round_trip(count, offset=offset, slot=slot, modulus=modulus)
            choices = list(plans(p))
            plan = next((q for q in choices if q.rebuild), choices[0])
            wire = bytearray(count.to_bytes(2, 'big')+bytes(range(count*4)))
            values, out = [0]*count, bytearray(p.size)
            initial = wire.hex()
            ok, checksum = ir.execute(p, wire, values, out, 511, modulus-1)
            self.assertTrue(ok)
            expected = wire+struct.pack(f'<{count}I', *values)+out+struct.pack('<Q', checksum)
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                source, harness, exe = root/'entry.S', root/'check.c', root/'check'
                source.write_text(emit(plan))
                harness.write_text(f'''#include <stdint.h>
#include <stdio.h>
extern int round_trip(uint8_t*,uint32_t*,uint8_t*,uint32_t,uint64_t*);
int main(void) {{
    uint8_t w[] = {{{','.join(map(str, bytes.fromhex(initial)))}}}, o[sizeof w];
    uint32_t v[{count}]; uint64_t sum = {modulus-1}ULL;
    if (round_trip(w,v,o,511,&sum) != 1) return 1;
    for (size_t i=0; i<sizeof w; i++) printf("%02x",w[i]);
    for (size_t i=0; i<sizeof v; i++) printf("%02x",((uint8_t*)v)[i]);
    for (size_t i=0; i<sizeof o; i++) printf("%02x",o[i]);
    for (size_t i=0; i<sizeof sum; i++) printf("%02x",((uint8_t*)&sum)[i]);
    w[0] ^= 1; uint64_t old = sum;
    return round_trip(w,v,o,511,&sum) != 0 || sum != old;
}}''')
                trial.sandbox([trial.GCC, *trial.FLAGS, '-static', '/check.c', '/entry.S', '-o', '/product'],
                              {'check.c': harness, 'entry.S': source}, tools=True, output=exe)
                self.assertEqual(trial.sandbox(['/check'], {'check': exe}), expected.hex())
