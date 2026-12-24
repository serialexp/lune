import errno
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import probes
import qualify
import timed


def reading(i, **changes):
    def row(n, chain, ins):
        data = dict(n=n, chain=chain, before=3, after=3, ns=n, enabled=n, running=n,
                    cycles=n, instructions=n*ins, error=0, sibling_ns=0)
        if not chain:
            data.update(changes)
        return ' '.join(str(data[k]) for k in qualify.FIELDS)
    return f'{row(timed.CHAIN, 1, 18)}\n{row(timed.TRIPS, 0, 4)}\n{i} 0x100 0x1000\n'.encode()+b'\nstate'


def sample(i, ticks=(0, 1), **changes):
    return timed.decode(reading(i, **changes), i, dict(entry=256, instructions=4), b'\nstate', 3, ticks)


def summarize(context, runs, model):
    stats = timed.Context(context, model, qualify.TARGET)
    for i in range(0, len(runs), 2):
        stats.add(i//2, runs[i:i+2])
    return stats.summary()


class Measurements(unittest.TestCase):
    def test_reject(self):
        for changes, reason in [(dict(running=0), 'multiplexed'), (dict(cycles=0), 'missing'),
                                (dict(instructions=1), 'instructions'), (dict(after=4), 'migration'),
                                (dict(ns=0), 'clock'), (dict(error=13), 'errno:13'),
                                (dict(ticks=(0, 0)), 'sibling'), (dict(sibling_ns=-1), 'sibling'),
                                (dict(ticks=(2, 20)), 'sibling')]:
            self.assertEqual(sample(0, **changes)['rows'][1]['rejected'], reason)

    def test_identity_output_and_size(self):
        for raw in (reading(1), reading(0)[:-1], reading(0)+b'x', reading(0, n=0), reading(0, chain=1)):
            with self.assertRaises(ValueError):
                timed.decode(raw, 0, dict(entry=256, instructions=4), b'\nstate', 3, (0, 1))
        with self.assertRaisesRegex(ValueError, 'target'):
            timed.decode(reading(0), 0, dict(entry=257, instructions=4), b'\nstate', 3, (0, 1))

    def test_pairs(self):
        runs = [sample(i) for i in [2, 3, 3, 2]*12]
        self.assertEqual(summarize(1, runs, 'other')['rejected_pairs'], {'wrong_target': 24})
        for i in range(0, 24, 2):
            runs[i] = sample(runs[i]['index'], error=13)
        result = summarize(1, runs, qualify.TARGET)
        self.assertTrue(result['sufficient_pairs'])
        self.assertEqual(result['clean_pairs'], 12)
        self.assertEqual(result['observational_thread_time'][0]['samples'], 24)
        runs[24] = sample(2, before=0)
        result = summarize(1, runs, qualify.TARGET)
        self.assertFalse(result['sufficient_pairs'])
        self.assertEqual(result['observational_thread_time'][0]['samples'], 23)
        with self.assertRaises(ValueError):
            summarize(1, runs[:-1], qualify.TARGET)
        with self.assertRaises(ValueError):
            summarize(1, [runs[1], runs[0], *runs[2:]], qualify.TARGET)

    def test_repeated_or_missing_round(self):
        stats = timed.Context(0, qualify.TARGET, qualify.TARGET)
        stats.add(0, [sample(0), sample(1)])
        for i in (0, 3):
            with self.assertRaisesRegex(ValueError, 'order'):
                stats.add(i, [sample(j) for j in timed.order(0, i)])
        with self.assertRaisesRegex(ValueError, 'incomplete'):
            stats.summary()

    def test_interleaved_drift_preserves_arm_chronology(self):
        stats = [timed.Context(c, qualify.TARGET, qualify.TARGET) for c in range(8)]
        for i, row in enumerate(timed.schedule(8)):
            for c in row:
                pair = [sample(j, ns=timed.TRIPS*(i+1 if j%2 else 1)) for j in timed.order(c, i)]
                stats[c].add(i, pair)
        for context in stats:
            a, b = context.summary()['observational_thread_time']
            self.assertEqual(a['ratio_drift'], 0)
            self.assertEqual(b['ratio_drift'], 22.5/2.5-1)
            self.assertEqual(b['probe_ns'], 12.5)

    def test_balanced_rounds(self):
        for count in (8, 80, 128):
            rounds = timed.schedule(count)
            self.assertEqual(rounds, timed.schedule(count))
            self.assertEqual(len(rounds), 24)
            for row in rounds:
                self.assertEqual(sorted(row), list(range(count)))
            for context in range(count):
                positions = [i*count+row.index(context) for i, row in enumerate(rounds)]
                for parity in (0, 1):
                    quarters = [p%count*4//count for p in positions[parity::2]]
                    self.assertEqual(sorted(quarters), sorted(list(range(4))*3))
                self.assertTrue(all(b-a > count//2 for a, b in zip(positions, positions[1:])))
            if count == 128:
                self.assertEqual(rounds[0][:8], [88, 96, 8, 80, 72, 48, 40, 0])
                for row in rounds:
                    for start in range(0, count, 16):
                        groups = [c//32 for c in row[start:start+16]]
                        self.assertEqual(sorted(groups), sorted(list(range(4))*4))
        for n in (0, 7, 127, 136):
            with self.assertRaises(ValueError):
                timed.schedule(n)

    def test_collection_contract(self):
        env = {'model name': qualify.TARGET, 'topology/thread_siblings_list': '3,15'}

        def build(root, *, timed, image):
            self.assertEqual(image, 'public')
            self.assertTrue(timed)
            (root/'probes').write_bytes(b'image')
            return dict(hashes={'probes': qualify.trial.digest(b'image')},
                        cases=[dict(kind=k, spec=s) for k, s in list(probes.cases())[:16]])

        def observe(exe, index, case, expected, cpu, sibling, disabled):
            self.assertTrue((exe.parent/'manifest.json').exists())
            self.assertEqual((cpu, sibling, disabled), (3, 15, False))
            if exe.parent.name == 'tampered' and index == 0:
                (exe.parent/'manifest.json').write_text('{}')
            return sample(index, error=13 if index == 7 else 0)

        with (tempfile.TemporaryDirectory() as d, patch.object(probes, 'build', build),
              patch.object(timed, 'observe', observe), patch.object(qualify, 'environment', return_value=env)):
            root = Path(d)/'out'
            report = timed.collect(root, 3)
            self.assertTrue(report['observational_only'])
            self.assertEqual(report['contexts'][0]['clean_pairs'], 24)
            runs = [json.loads(line) for line in (root/'runs.jsonl').read_text().splitlines()]
            manifest = json.loads((root/'manifest.json').read_text())
            self.assertEqual(manifest['context_rounds'], timed.schedule(8))
            for name, digest in report['hashes'].items():
                self.assertEqual(digest, qualify.trial.digest((root/name).read_bytes()))
            self.assertEqual([(r['repetition'], r['context'], r['index']) for r in runs],
                             [(i, c, j) for i, row in enumerate(manifest['context_rounds'])
                              for c in row for j in timed.order(c, i)])
            for c, summary in enumerate(report['contexts']):
                records = [r for r in runs if r['context'] == c]
                self.assertEqual(summary, summarize(c, records, qualify.TARGET))
                self.assertEqual(summary['clean_pairs'], 0 if c == 3 else 24)
            with patch('timed.observe', side_effect=observe) as child:
                checks = iter([{'unit': 'dedicated'}, {'unit': 'lost'}])
                with self.assertRaisesRegex(ValueError, 'reservation changed'):
                    timed.collect(Path(d)/'lost', 3, guard=lambda: next(checks))
                child.assert_not_called()
                self.assertFalse((Path(d)/'lost/summary.json').exists())
            with self.assertRaisesRegex(ValueError, 'manifest changed'):
                timed.collect(Path(d)/'tampered', 3)
            self.assertFalse((Path(d)/'tampered/summary.json').exists())
            with self.assertRaises(FileExistsError):
                timed.collect(root, 3)
            with patch.object(qualify, 'environment', side_effect=[env, dict(env, changed=True)]):
                with self.assertRaisesRegex(ValueError, 'environment'):
                    timed.collect(Path(d)/'changed', 3)
                self.assertFalse((Path(d)/'changed/summary.json').exists())

    def test_timed_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            report = probes.build(root, timed=True)
            with tempfile.TemporaryDirectory() as other:
                self.assertEqual(report, probes.build(Path(other), timed=True))
            cpu = min(os.sched_getaffinity(0))
            threads = qualify.environment(cpu)['topology/thread_siblings_list']
            sibling = next((int(s) for s in threads.split(',') if s != str(cpu)), cpu ^ 1)
            for i, case in enumerate(report['cases']):
                if i%64 not in (0, 63):
                    continue
                expected = probes.reference(case['kind'], case['spec'], timed.TRIPS)
                run = timed.observe(root/'probes', i, case, expected, cpu, sibling, True)
                self.assertEqual([r['rejected'] for r in run['rows']], [f'errno:{errno.ENOSYS}']*2)
            for bad in ('-1', '256', '1x', '9999999999999999999999'):
                cmd = ['taskset', '-c', str(cpu), root/'probes', bad, '1', str(sibling)]
                self.assertNotEqual(subprocess.run(cmd, timeout=5).returncode, 0)
