#!/usr/bin/env python3
"""Tests for fuzz_jit.py: its programs and its comparison. `just fuzz` runs them."""

import os
import re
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

    def test_programs_run_in_traces(self):
        # Without a trace a program compares tier 0 with itself, and a shape
        # that stops tracing would go on passing.
        self.assertTrue(os.path.exists(MAHINA), f"no mahina at {MAHINA}: zig build first")
        for shape in fuzz_jit.SHAPES:
            with self.subTest(shape=shape):
                entered, hash_traces = self.traced(shape, range(40))
                self.assertGreaterEqual(len(entered), 30, f"seeds that entered a trace: {entered}")
                if shape == "memory":
                    # One trace that both stores and loads a hash field: the
                    # case this shape is for.
                    self.assertGreaterEqual(len(hash_traces), 8, f"seeds with such a trace: {hash_traces}")

    def traced(self, shape, seeds):
        """The seeds that entered a trace, and those with a hash load and store in one trace."""
        entered, hash_traces = [], []
        flags = [*fuzz_jit.R.TIERS["jit"], "--jit-stats", "--dump-traces"]
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "program.lua")
            for seed in seeds:
                with open(path, "w") as fh:
                    fh.write(fuzz_jit.generate(shape, seed))
                _, _, stderr = fuzz_jit.run_program(MAHINA, flags, path, 120)
                text = stderr.decode(errors="replace")
                if int(re.search(r"trace entries: +(\d+)", text)[1]) > 0:
                    entered.append(seed)
                for trace in re.split(r"^trace ", text, flags=re.M)[1:]:
                    if {"hload", "hstore"} <= set(re.findall(r"^  %\d+ +(\w+)", trace, re.M)):
                        hash_traces.append(seed)
                        break
        return entered, hash_traces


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

    def test_closures_shape_is_registered_and_varies(self):
        self.assertIn("closures", fuzz_jit.SHAPES)
        self.assertNotEqual(fuzz_jit.generate("closures", 0), fuzz_jit.generate("closures", 1))

    def test_long_shape_is_registered_and_varies(self):
        self.assertIn("long", fuzz_jit.SHAPES)
        self.assertNotEqual(fuzz_jit.generate("long", 0), fuzz_jit.generate("long", 1))

    def test_strings_shape_is_registered_and_varies(self):
        self.assertIn("strings", fuzz_jit.SHAPES)
        self.assertNotEqual(fuzz_jit.generate("strings", 0), fuzz_jit.generate("strings", 1))

    def test_closures_shape_rotates_callbacks(self):
        texts = [fuzz_jit.generate("closures", seed) for seed in range(40)]
        self.assertTrue(any("rf_a, rf_b = rf_b, rf_a" in t for t in texts))
        self.assertTrue(any("rot_alias(nil)" in t for t in texts))
        self.assertTrue(any("mc_a, mc_b = mc_b, mc_a" in t for t in texts))

    def test_long_shape_exhausts_default_budgets(self):
        self.assertTrue(os.path.exists(MAHINA), f"no mahina at {MAHINA}: zig build first")
        flags = [*fuzz_jit.R.TIERS["jit"], "--dump-aborts", "--jit-stats"]
        too_long = 0
        no_snapshot = 0
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "program.lua")
            for seed in range(20):
                with open(path, "w") as fh:
                    fh.write(fuzz_jit.generate("long", seed))
                rc, _, stderr = fuzz_jit.run_program(MAHINA, flags, path, 120)
                self.assertEqual(0, rc)
                text = stderr.decode(errors="replace")
                if "too_long" in text:
                    too_long += 1
                if "no_snapshot=" in text:
                    no_snapshot += 1
        self.assertGreater(too_long, 0)
        self.assertGreater(no_snapshot, 0)

    def test_memory_shape_covers_grid_row_reads(self):
        texts = [fuzz_jit.generate("memory", seed) for seed in range(40)]
        self.assertTrue(any("local gs, rows, sink = {}, {}, {}" in t and "last[2] = 77" in t for t in texts))
        self.assertTrue(any("xs[81] = dg" in t and "print(abs_cnt, tostring({}))" in t for t in texts))
        self.assertTrue(all("print(tostring({}))" in t for t in texts))

    def test_variants_include_small_recorder_limits(self):
        v1 = fuzz_jit.variants("general", 17)
        v2 = fuzz_jit.variants("general", 17)
        self.assertEqual(v1, v2)
        flat = " ".join(" ".join(flags) for flags in v1.values())
        for flag in ("--trace-max-records", "--trace-max-slots", "--trace-max-depth", "--trace-max-length"):
            self.assertIn(flag, flat)

    def test_limit_flags_apply_only_to_traced_modes(self):
        rec = self.binary("rec", "import json\nprint(json.dumps(flags))")
        args = fuzz_jit.argparse.Namespace(
            trace_max_records=7, trace_max_slots=64, trace_max_depth=2, trace_max_length=120)
        lf = fuzz_jit.limit_flags_from_args(args)
        _, want, differences = self.check(rec, limit_flags=lf, check_keyframes=False)
        self.assertEqual(b"[]\n", want[1])
        self.assertEqual(["trace", "jit"], [d[1] for d in differences])
        for _, _, got in differences:
            for flag in lf:
                self.assertIn(flag.encode(), got[1])

    def test_aliases_shape_generates_freeze_and_setmetatable_through_aliases(self):
        saw_freeze = False
        saw_setmt = False
        saw_tclone = False
        saw_sencode = False
        for seed in range(40):
            src = fuzz_jit.generate("aliases", seed)
            if "table.freeze(u)" in src:
                saw_freeze = True
            if "setmetatable(u," in src:
                saw_setmt = True
            if "table.clone(" in src:
                saw_tclone = True
            if "string.encode(" in src:
                saw_sencode = True
        self.assertTrue(saw_freeze and saw_setmt and saw_tclone and saw_sencode)

    def test_mutate_shape_covers_properties_and_aliases(self):
        self.assertIn("mutate", fuzz_jit.SHAPES)
        texts = [fuzz_jit.generate("mutate", seed) for seed in range(160)]
        self.assertTrue(any("table.freeze(" in t for t in texts))
        self.assertTrue(any("setmetatable(" in t for t in texts))
        self.assertTrue(any("string.encode(" in t for t in texts))
        self.assertTrue(any("coroutine.create(" in t for t in texts))
        self.assertTrue(any("local function uv_mut" in t for t in texts))
        self.assertTrue(any("local trig" in t and "setmetatable(" in t for t in texts))
        self.assertTrue(any("local function mut_callee" in t for t in texts))
        self.assertTrue(any("local sel1, sel2" in t for t in texts))
        self.assertTrue(any("local isel = {}" in t for t in texts))
        self.assertTrue(any("__newindex = function(" in t for t in texts))
        self.assertTrue(all("tostring({})" in t for t in texts))

    def test_regions_shape_is_registered_and_varies(self):
        self.assertIn("regions", fuzz_jit.SHAPES)
        texts = [fuzz_jit.generate("regions", seed) for seed in range(40)]
        self.assertEqual(len(texts), len(set(texts)))
        self.assertTrue(any("for r = 1," in t for t in texts))
        self.assertTrue(all("tostring({})" in t for t in texts))

    def test_random_configs_are_deterministic_and_include_thresholds_and_switches(self):
        sup = frozenset(fuzz_jit.OPTIONAL_TRACE_FLAGS)
        c1 = fuzz_jit.random_configs("glue", 42, count=8, supported=sup)
        c2 = fuzz_jit.random_configs("glue", 42, count=8, supported=sup)
        self.assertEqual(c1, c2)
        flat = " ".join(" ".join(flags) for flags in c1.values())
        for flag in ("--trace-hotguard", "--trace-silent-budget", "--trace-hotloop", "--trace-barren-budget"):
            self.assertIn(flag, flat)
        self.assertTrue(any(sw in flat for sw in (
            "--jit-no-committed-exits", "--jit-no-exit-side-native", "--jit-no-loop-lane")))
        # Without optional flags advertised, none of them are emitted.
        c_plain = fuzz_jit.random_configs("glue", 42, count=8, supported=frozenset())
        flat_plain = " ".join(" ".join(flags) for flags in c_plain.values())
        for flag in fuzz_jit.OPTIONAL_TRACE_FLAGS:
            self.assertNotIn(flag, flat_plain)

    def test_traced_hang_is_reported_apart_from_slow_tier0(self):
        # Fast tier 0, endless loop on --jit-native -> reported as 'hang' (not 'timeout').
        hanger = self.binary("hanger", "import time\nif '--jit-native' in flags:\n    time.sleep(60)\nprint(1)")
        _, want, _, details = fuzz_jit.check_detailed(
            "glue", 7, [hanger], self.tmp, with_variants=False, timeout=10.0,
            check_keyframes=False, hang_timeout=0.3, hang_mult=5.0)
        self.assertEqual(0, want[0])
        self.assertEqual([("jit", "hang")], [(m, g[0]) for _, m, _, g in details])
        self.assertIn("--jit-native", fuzz_jit.format_flags(details[0][2]))
        self.assertIn("HANG", fuzz_jit.describe(details[0][3]))

    def test_keyframe_difference_is_detected_and_safepoint_seq_is_normalized(self):
        # Identical stdout, differing payload bytes in --trace -> flagged as a difference.
        kf_diff = self.binary("kf_diff", """
print("ok")
if "--emit-keyframe" in flags:
    kf = flags[flags.index("--emit-keyframe") + 1]
    body = b"B" * 20 if "--trace" in flags and "--jit-native" not in flags else b"A" * 20
    with open(kf, "wb") as fh:
        fh.write(body + b"\\x01" * 8 + b"\\x00" * 46)
""")
        path, _, diffs = self.check(kf_diff)
        self.assertEqual(["trace"], [d[1] for d in diffs])
        self.assertIn(b"keyframe differs:", diffs[0][2][2])
        self.assertTrue(os.path.exists(path))

        # Differing ONLY in the 8-byte safepoint_seq at [-54:-46] -> ignored, passes.
        kf_seq = self.binary("kf_seq", """
print("ok")
if "--emit-keyframe" in flags:
    kf = flags[flags.index("--emit-keyframe") + 1]
    seq = b"\\x02" * 8 if "--jit-native" in flags else b"\\x01" * 8
    with open(kf, "wb") as fh:
        fh.write(b"A" * 20 + seq + b"\\x00" * 46)
""")
        path2, _, diffs2 = self.check(kf_seq)
        self.assertEqual([], diffs2)
        self.assertFalse(os.path.exists(path2))


if __name__ == "__main__":
    unittest.main()
