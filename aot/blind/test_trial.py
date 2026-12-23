import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import trial
import paired

CPU = min(os.sched_getaffinity(0))
CONTROL = trial.HERE / 'control' / 'entry.c'


class TrialTests(unittest.TestCase):
    def test_export_is_closed_and_fresh(self):
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / 'packet'
            trial.export(dest)
            self.assertEqual({f.name for f in dest.iterdir()}, {'TASK.md', 'codec.h'})
            for name, data in trial.packet().items():
                self.assertEqual((dest / name).read_bytes(), data)
                self.assertFalse((dest / name).is_symlink())
                for marker in (b'mahina', b'astra', b'split10', b'lune', b'ryzen-9900x.txt'):
                    self.assertNotIn(marker, data.lower())
            with self.assertRaises(FileExistsError):
                trial.export(dest)
            with self.assertRaises(ValueError):
                trial.export(trial.HERE / 'packet')

    def test_compile_environment_is_empty_of_trial_history(self):
        with patch.dict(os.environ, {'FAKE_TRIAL_CANARY': 'prior-result'}):
            with tempfile.TemporaryDirectory() as tmp:
                source = Path(tmp) / 'entry.c'
                source.write_text('''
#if __has_include("/judge.c") || __has_include("/proc/self/environ") || __has_include("/etc/passwd")
#error unexpected host visibility
#endif
''')
                trial.sandbox([trial.GCC, '-fsyntax-only', '/entry.c'], {'entry.c': source}, tools=True)
                with self.assertRaisesRegex(ValueError, 'sandbox exit'):
                    trial.sandbox([trial.GCC, '-dumpfullversion'], {})

    def test_runtime_mounts_and_environment(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / 'probe.c'
            exe = Path(tmp) / 'probe'
            source.write_text('''
#include <unistd.h>
#include <stdlib.h>
int main(void) {
    return getenv("FAKE_TRIAL_CANARY") || !access("/usr/bin/gcc", F_OK) ||
           !access("/home", F_OK) || !access("/proc", F_OK) ||
           !access("/entry.c", F_OK) || !access("/judge.c", F_OK);
}
''')
            trial.sandbox([trial.GCC, '-static', '/probe.c', '-o', '/product'],
                          {'probe.c': source}, tools=True, output=exe)
            with patch.dict(os.environ, {'FAKE_TRIAL_CANARY': 'prior-result'}):
                trial.sandbox(['/probe'], {'probe': exe})

    def test_real_control_and_assembly(self):
        with tempfile.TemporaryDirectory() as tmp:
            # Exercise .S with the same control, not a second hand-written codec.
            asm = Path(tmp) / 'entry.S'
            trial.sandbox([trial.GCC, *trial.FLAGS, '-S', '/entry.c', '-o', '/product'],
                          {'entry.c': CONTROL, 'codec.h': trial.HERE / 'packet/codec.h'},
                          tools=True, output=asm)
            for src in (CONTROL, asm):
                result = trial.evaluate(src, CPU, 1234)
                for n in trial.ROUNDS:
                    row = result['scores'][n]
                    self.assertEqual(row['callable_ns'], row['median_ns']['decode'] + row['median_ns']['encode'])
                    self.assertEqual(len(row['raw_batch_ns']['round_trip']), 13)
                self.assertIn('<round_trip>', result['disassembly'])

    def test_reject_invalid_entries(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'entry.c'
            for name, body, error in (
                ('bad count', '', 'check failed'),
                ('extra export', 'int extra(void){return 0;}', 'three ABI exports'),
                ('constructor', '__attribute__((constructor)) static void init(void){__asm__ volatile("nop");}', 'lifecycle'),
            ):
                with self.subTest(name=name):
                    code = CONTROL.read_text()
                    if name == 'bad count':
                        code = '''#include "codec.h"
static int original_decode(const uint8_t*, size_t, uint32_t*, size_t);
#define decode original_decode
''' + code + '''
#undef decode
int decode(const uint8_t *w, size_t len, uint32_t *v, size_t n) {
    return n == 65535 ? 0 : original_decode(w, len, v, n);
}
'''
                    path.write_text(code + body)
                    with self.assertRaisesRegex(ValueError, error):
                        trial.evaluate(path, CPU, 1234)

    def test_paired_order_and_seed(self):
        with patch('paired.trial.compiled') as build, patch('paired.trial.measure') as measure:
            from contextlib import nullcontext
            build.side_effect = [nullcontext((key, {})) for key in ('a', 'b')]
            result = paired.compare('a', 'b', CPU, 1, 2)
            self.assertEqual([list(p) for p in result['pairs']], [['old', 'new'], ['new', 'old']])
            self.assertEqual([c.args for c in measure.call_args_list], [(k, CPU, 1) for k in 'abba'])
            self.assertEqual(build.call_count, 2)
        with self.assertRaises(ValueError):
            paired.compare('a', 'b', CPU, 1, 51)

    def test_malformed_results(self):
        for bad in ('', '50000 -1 5', '50000 2 0', '1 1 1'):
            with self.assertRaises(ValueError):
                trial.summarize(bad)


if __name__ == '__main__':
    unittest.main()
