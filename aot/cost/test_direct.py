from dataclasses import replace
from pathlib import Path
import subprocess
import unittest

import direct
import optimize
from packed_ir import round_trip
from packed_lower import plans

EXE = Path(__file__).resolve().parents[2]/'.zig-cache/aot-direct'


class Direct(unittest.TestCase):
    def test_protocol(self):
        plan = next(plans(round_trip()))
        self.assertEqual(len(direct.request(plan)), 11)
        for invalid in (replace(plan, blocks=()), replace(plan, blocks=((0, 8), (7, 32))),
                        replace(plan, magic=0), replace(plan, modulus=0)):
            with self.assertRaises(ValueError):
                direct.request(invalid)
        for batch in ([], [plan]*65):
            with self.assertRaises(ValueError):
                direct.compile_all(EXE, batch)

    @unittest.skipUnless(EXE.exists(), 'run just aot-direct-build first')
    def test_native(self):
        batch = list(plans(round_trip()))
        images = direct.compile_all(EXE, batch)
        entries = list(optimize.candidates())
        self.assertEqual(len(images), 48)
        for entry in (entries[0], entries[-1]):
            actual = direct.trace(images[entry.key])
            witness = optimize.verify(entry)
            direct.compare(actual, witness)
            call = actual['operations'][5]
            saved = call['encoding']
            call['encoding'] = 'e800000000'
            with self.assertRaisesRegex(ValueError, 'caller target'):
                direct.compare(actual, witness)
            call['encoding'] = saved
            actual['operations'][6]['encoding'] = '90'
            with self.assertRaisesRegex(ValueError, 'differs'):
                direct.compare(actual, witness)
        for count in range(1, 17):
            shapes = list(plans(round_trip(count, slot=count-1, modulus=97)))
            self.assertEqual(len(direct.compile_all(EXE, shapes)), len(shapes))

    @unittest.skipUnless(EXE.exists(), 'run just aot-direct-build first')
    def test_invalid_request(self):
        for packet in (b'AOT1\x00', b'AOT1\x41', b'AOT1\x01'+bytes(11), b'AOT1\x01'):
            r = subprocess.run([EXE], input=packet, capture_output=True, timeout=5)
            self.assertNotEqual(r.returncode, 0)
            self.assertFalse(r.stdout)
