from pathlib import Path
import json
import subprocess
import struct
import tempfile
import unittest

import direct
from packed_lower import plans
from path_score import packed_extractor
from selection import Unsupported

from packed_ir import round_trip
from source_packed import derive

ROOT = Path(__file__).resolve().parents[2]
AST = ROOT/'.zig-cache/aot-ast'
SOURCE = (ROOT/'bench/small_array.lua').read_bytes()
EXE = ROOT/'.zig-cache/aot-direct'
CLI = ROOT/'zig-out/bin/mahina'


def variant(n):
    prefix = SOURCE.split(b'-- Independent')[0]
    payload = ', '.join(str(0xffffffff-i) for i in range(n))
    return prefix + f'''
local src, dst, lanes = zeros({2+4*n}), zeros({2+4*n}), zeros({n})
assert(encode({{ {payload} }}, src))
local acc = 96
for k = rounds, 1, -1 do
    src[#src] = k % 256
    assert(decode(src, lanes))
    assert(encode(lanes, dst))
    assert(same(dst, src))
    acc = (acc + lanes[#lanes]) % 97
end
print(acc)
'''.encode()


@unittest.skipUnless(AST.exists(), 'run just aot-direct-build first')
class Source(unittest.TestCase):
    def test_unchanged(self):
        loop = derive(AST, SOURCE)
        self.assertEqual(loop.program, round_trip())
        self.assertEqual(loop.wire, bytes.fromhex('000a')+b''.join(i.to_bytes(4, 'big') for i in range(1, 11)))

    def test_independent_of_names_and_layout(self):
        for n in range(1, 17):
            source = variant(n).replace(b'decode', b'unpack_be').replace(b'floor(x / 256)', b'(x // 256)')
            loop = derive(AST, source)
            self.assertEqual(loop.program, round_trip(n, offset=1+4*n, slot=n-1, modulus=97))
            self.assertIsInstance(packed_extractor(loop.program)({}), Unsupported)
            self.assertLess(loop.steps, 50000)

    def test_reject_unproven_facts(self):
        for old, new in [
            (b'zeros(42), zeros(10)', b'zeros(41), zeros(10)'),
            (b'local checksum = 0', b'out = wire\nlocal checksum = 0'),
            (b'local checksum = 0', b'wire[5] = 256\nlocal checksum = 0'),
            (b'local checksum = 0', b'wire[1] = 1\nlocal checksum = 0'),
            (b'local checksum = 0', b'local checksum = 1000000007'),
            (b'left % 256', b'left % 255'),
            (b'left % 256', b'left % 256\n    wire[44] = 0'),
            (b'left % 256', b'left % 256\n    local old = values[1]'),
            (b'left % 256', b'left % 256\n    local bad = true / 2'),
            (b'left % 256', b'left % 256\n    print(left)'),
            (b'left % 256', b'left % 256\n    floor = math.floor'),
            (b'left % 256', b'left % 256\n    if left == 17 then error("rare") end'),
            (b'wire[j + 3]', b'wire[j + 2]'),
            (b'x / 65536', b'x / 65535'),
            (b'not same(wire, out)', b'false'),
            (b'rounds, 1, -1', b'rounds, 2, -1'),
            (b'print(checksum)', b'print(checksum + 1)'),
        ]:
            with self.subTest(change=new):
                self.assertIn(old, SOURCE)
                with self.assertRaises(ValueError):
                    derive(AST, SOURCE.replace(old, new))

    def test_limits(self):
        for source in (b'', b'\0', b' ' * 32769, SOURCE+b' if', variant(17),
                       b'local function f() return f() end\nf()\n'+SOURCE,
                       b'for a=1,66 do for b=1,66 do for c=1,66 do end end end\n'+SOURCE):
            with self.assertRaises(ValueError): derive(AST, source)

    @unittest.skipUnless(EXE.exists() and CLI.exists(), 'build direct and Mahina')
    def test_native_against_interpreter(self):
        for source in (SOURCE, variant(1), variant(3), variant(16)):
            loop = derive(AST, source)
            batch = list(plans(loop.program))
            images = direct.compile_all(EXE, batch)
            for n in (1, 257):
                with tempfile.TemporaryDirectory() as tmp:
                    src = Path(tmp)/'input.mah'
                    src.write_bytes(source)
                    expected = int(subprocess.check_output([CLI, src, str(n)]))
                for plan in (batch[0], batch[-1]):
                    image = images[plan.key]
                    graph = direct.trace(image, plan.count)
                    if plan.count == 1:
                        load = next(op for op in graph['operations'] if op['text'].startswith('vmovd '))
                        self.assertEqual([w['size'] for w in load['writes']], [4, 28])
                    self.assertEqual(direct.run(EXE, plan, image, loop.wire, loop.checksum, n), expected)
            for n in (0, -1, 1 << 32):
                with self.assertRaises(ValueError): direct.run(EXE, plan, image, loop.wire, loop.checksum, n)

    @unittest.skipUnless(EXE.exists(), 'build direct')
    def test_runner_rejects_invalid_state_and_wrong_image(self):
        loop = derive(AST, SOURCE)
        plan = next(plans(loop.program))
        for n, initial, wire in ((0, 0, loop.wire), (1, plan.modulus, loop.wire),
                                 (1, 0, bytes(42)), (1, 0, loop.wire[:-1])):
            request = b'RUN1\x01'+direct.request(plan)+struct.pack('<IQ', n, initial)+wire
            result = subprocess.run([EXE], input=request, capture_output=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(result.stdout)
        with self.assertRaisesRegex(ValueError, 'differs'):
            direct.run(EXE, plan, direct.Image(b'wrong', 0, 5), loop.wire, 0, 1)

    @unittest.skipUnless(EXE.exists(), 'build direct')
    def test_source_selection(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root/'alternate.mah'
            src.write_bytes(variant(3))
            cmd = ['python3', '-B', ROOT/'aot/cost/optimize.py', root/'result', '--direct', EXE,
                   '--source', src, '--model', 'count', '--rounds', '257']
            invalid = cmd[:-1]+['0']
            self.assertNotEqual(subprocess.run(invalid, capture_output=True).returncode, 0)
            self.assertFalse((root/'result').exists())
            subprocess.check_output(cmd)
            report = json.loads((root/'result/selection.json').read_text())
            self.assertEqual(report['frontend']['words'], 3)
            self.assertEqual(report['frontend']['executed'], report['shortlist'][0])
            self.assertEqual(report['frontend']['result'], (96+sum(0xffffff00+(i%256) for i in range(1, 258)))%97)
