from hashlib import sha256
from pathlib import Path
import json
import subprocess
import struct
import tempfile
import unittest

import direct
from packed_lower import plans
from packed_ir import round_trip

ROOT = Path(__file__).resolve().parents[2]
COMPILER = ROOT/'.zig-cache/aot-compile'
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


def compile_source(source, rounds=257):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        path = root/'input.mah'
        path.write_bytes(source)
        result = subprocess.run([COMPILER, 'source', 'both', path, str(rounds), root/'reports'],
                                env={'PATH': ''}, capture_output=True, timeout=10)
        if result.returncode:
            if result.returncode < 0 or (root/'reports').exists():
                raise AssertionError(result.stderr)
            raise ValueError(result.stderr)
        reports = {}
        for model in ('dependency', 'count'):
            directory = root/'reports'/model
            report = reports[model] = json.loads((directory/'selection.json').read_text())
            images = list(directory.glob('*/round_trip.bin'))
            if report['shortlist']:
                image, = images
                assert image.parent.name == report['shortlist'][0] == report['frontend']['executed']
                assert sha256(image.read_bytes()).hexdigest() == report['candidates'][0]['binary']
            else:
                assert not images and report['frontend']['result'] is None
        return reports


@unittest.skipUnless(COMPILER.exists(), 'run just aot-direct-build first')
class Source(unittest.TestCase):
    def test_unchanged(self):
        reports = compile_source(SOURCE)
        for model, size in [('dependency', 4), ('count', 6)]:
            report = reports[model]
            self.assertEqual(len(report['candidates']), 48)
            self.assertEqual(len(report['shortlist']), size)
            loop = report['frontend']
            self.assertEqual(loop['result'], 625103884)
            self.assertEqual(loop['source_sha256'], sha256(SOURCE).hexdigest())
            self.assertEqual(len(loop['effects']), 24)
            self.assertEqual(bytes.fromhex(loop['initial_wire']), struct.pack('>H10I', 10, *range(1, 11)))

    def test_independent_of_names_and_layout(self):
        for n in range(1, 17):
            source = variant(n).replace(b'decode', b'unpack_be').replace(b'floor(x / 256)', b'(x // 256)')
            reports = compile_source(source)
            loop = reports['count']['frontend']
            self.assertEqual(loop['words'], n)
            self.assertEqual(loop['effects'][0], {'patch': 1+4*n})
            self.assertEqual(loop['effects'][-1], {'accumulate': {'slot': n-1, 'modulus': 97}})
            self.assertEqual(loop['result'], (96+sum(0xffffff00+(i%256) for i in range(1, 258)))%97)
            self.assertFalse(reports['dependency']['shortlist'])
            self.assertTrue(reports['dependency']['unsupported'])
            self.assertLess(loop['analysis_steps'], 50000)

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
                    compile_source(SOURCE.replace(old, new))

    def test_limits(self):
        for source in (b'', b'\0', b' ' * 32769, SOURCE+b' if', variant(17),
                       b'local function f() return f() end\nf()\n'+SOURCE,
                       b'for a=1,66 do for b=1,66 do for c=1,66 do end end end\n'+SOURCE):
            with self.assertRaises(ValueError): compile_source(source)

    @unittest.skipUnless(EXE.exists() and CLI.exists(), 'build direct and Mahina')
    def test_native_against_interpreter(self):
        for source in (SOURCE, variant(1), variant(3), variant(16)):
            report = compile_source(source)['count']['frontend']
            count = report['words']
            program = round_trip() if source == SOURCE else round_trip(count, offset=1+4*count, slot=count-1, modulus=97)
            wire, checksum = bytes.fromhex(report['initial_wire']), report['initial_checksum']
            batch = list(plans(program))
            images = direct.compile_all(EXE, batch)
            for n in (1, 257):
                with tempfile.TemporaryDirectory() as tmp:
                    src = Path(tmp)/'input.mah'
                    src.write_bytes(source)
                    expected = int(subprocess.check_output([CLI, src, str(n)]))
                    self.assertEqual(int(subprocess.check_output([COMPILER, 'run', 'count', src, str(n)], env={'PATH': ''})), expected)
                for plan in (batch[0], batch[-1]):
                    image = images[plan.key]
                    graph = direct.trace(image, plan.count)
                    if plan.count == 1:
                        load = next(op for op in graph['operations'] if op['text'].startswith('vmovd '))
                        self.assertEqual([w['size'] for w in load['writes']], [4, 28])
                    self.assertEqual(direct.run(EXE, plan, image, wire, checksum, n), expected)
            for n in (0, -1, 1 << 32):
                with self.assertRaises(ValueError): direct.run(EXE, plan, image, wire, checksum, n)

    @unittest.skipUnless(EXE.exists(), 'build direct')
    def test_runner_rejects_invalid_state_and_wrong_image(self):
        payload = struct.pack('>H10I', 10, *range(1, 11))
        plan = next(plans(round_trip()))
        for n, initial, wire in ((0, 0, payload), (1, plan.modulus, payload),
                                 (1, 0, bytes(42)), (1, 0, payload[:-1])):
            request = b'RUN1\x01'+direct.request(plan)+struct.pack('<IQ', n, initial)+wire
            result = subprocess.run([EXE], input=request, capture_output=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(result.stdout)
        with self.assertRaisesRegex(ValueError, 'differs'):
            direct.run(EXE, plan, direct.Image(b'wrong', 0, 5), payload, 0, 1)

    @unittest.skipUnless(EXE.exists(), 'build direct')
    def test_source_selection(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root/'alternate.mah'
            src.write_bytes(variant(3))
            cmd = [COMPILER, 'source', 'count', src, '257', root/'result']
            invalid = cmd[:-2]+['0', root/'result']
            self.assertNotEqual(subprocess.run(invalid, capture_output=True).returncode, 0)
            self.assertFalse((root/'result').exists())
            subprocess.check_output(cmd)
            self.assertNotEqual(subprocess.run(cmd, capture_output=True).returncode, 0)
            report = json.loads((root/'result/selection.json').read_text())
            self.assertEqual(report['frontend']['words'], 3)
            self.assertEqual(report['frontend']['executed'], report['shortlist'][0])
            self.assertEqual(report['frontend']['result'], (96+sum(0xffffff00+(i%256) for i in range(1, 258)))%97)
