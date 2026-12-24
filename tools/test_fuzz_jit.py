#!/usr/bin/env python3
"""Tests for fuzz_jit.py: its programs and its comparison. `just fuzz` runs them."""

import os
import stat
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fuzz_jit  # noqa: E402

MAHINA = os.environ.get("MAHINA", fuzz_jit.DEFAULT_MAHINA)


class GeneratorTest(unittest.TestCase):
    def test_a_seed_gives_the_same_program_in_every_process(self):
        # Another hash seed, so that no choice may depend on set or dict hashes.
        for hash_seed in ("1", "2"):
            shown = subprocess.run(
                [sys.executable, fuzz_jit.__file__, "0-19", "--show"], check=True, capture_output=True,
                text=True, env={**os.environ, "PYTHONHASHSEED": hash_seed}).stdout
            here = "".join(f"-- {shape} {seed}\n{fuzz_jit.generate(shape, seed)}"
                           for seed in range(20) for shape in fuzz_jit.SHAPES)
            self.assertEqual(here, shown)

    def test_seeds_and_shapes_give_different_programs(self):
        programs = {fuzz_jit.generate(shape, seed) for shape in fuzz_jit.SHAPES for seed in range(50)}
        self.assertEqual(50 * len(fuzz_jit.SHAPES), len(programs))

    def test_programs_run_on_tier_0(self):
        self.assertTrue(os.path.exists(MAHINA), f"no mahina at {MAHINA}: zig build first")
        with tempfile.TemporaryDirectory() as tmp:
            for shape in fuzz_jit.SHAPES:
                for seed in range(25):
                    with self.subTest(shape=shape, seed=seed):
                        path = os.path.join(tmp, "program.lua")
                        with open(path, "w") as fh:
                            fh.write(fuzz_jit.generate(shape, seed))
                        rc, stdout, stderr = fuzz_jit.run_program(MAHINA, [], path, 120)
                        self.assertEqual((0, b""), (rc, stderr))
                        self.assertNotEqual(b"", stdout)


class CheckTest(unittest.TestCase):
    """The comparison, against stand-ins for the binary."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.tmp = temporary.name

    def binary(self, name, body):
        path = os.path.join(self.tmp, name)
        with open(path, "w") as fh:
            fh.write(f"#!{sys.executable}\nimport sys\nflags = sys.argv[1:-1]\n{body}\n")
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        return path

    def check(self, *binaries, **kw):
        options = {"with_variants": False, "timeout": 60, **kw}
        return fuzz_jit.check("glue", 7, list(binaries), self.tmp, **options)

    def test_a_program_that_agrees_is_deleted(self):
        path, want, differences = self.check(self.binary("same", "print(1)"), with_variants=True)
        self.assertEqual((0, b"1\n", b""), want)
        self.assertEqual([], differences)
        self.assertFalse(os.path.exists(path))

    def test_a_program_that_differs_is_named_and_kept(self):
        same = self.binary("same", "print(1)")
        broken = self.binary("broken", "print(2 if '--jit-native' in flags else 1)")
        path, _, differences = self.check(same, broken)
        self.assertEqual([(broken, "jit", (0, b"2\n", b""))], differences)
        self.assertEqual("glue-7.lua", os.path.basename(path))
        with open(path) as fh:
            self.assertEqual(fuzz_jit.generate("glue", 7), fh.read())

    def test_an_exit_code_or_another_error_is_a_difference(self):
        crash = self.binary("crash", "print(1)\nsys.exit(1 if '--trace' in flags else 0)")
        self.assertEqual(["trace"], [d[1] for d in self.check(crash)[2]])
        message = self.binary("message", "sys.exit('at 2' if '--trace' in flags else 'at 1')")
        self.assertEqual(["trace"], [d[1] for d in self.check(message)[2]])

    def test_a_program_tier_0_cannot_finish_is_kept(self):
        hung = self.binary("hung", "import time\ntime.sleep(60)")
        path, want, _ = self.check(hung, timeout=0.2)
        self.assertEqual("timeout", want[0])
        self.assertTrue(os.path.exists(path))

    def test_seed_ranges(self):
        self.assertEqual(range(5, 6), fuzz_jit.seed_range("5"))
        self.assertEqual(range(5, 10), fuzz_jit.seed_range("5-9"))
        for bad in ("", "x", "9-5", "-5"):
            with self.assertRaises(fuzz_jit.argparse.ArgumentTypeError):
                fuzz_jit.seed_range(bad)


if __name__ == "__main__":
    unittest.main()
