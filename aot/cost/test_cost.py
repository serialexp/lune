import json
import os
import unittest

import corpus
import qualify
import split


def fixture():
    runs = []
    for i in range(12):
        rows = [dict(n=n, chain=c, before=3, after=3, ns=n*(1+c), enabled=n, running=n,
                     cycles=n*(1+15*c), instructions=n*(2+16*c), error=0, sibling_ns=0)
                for n in qualify.SIZES for c in (0, 1)]
        runs.append(dict(rows=rows[::-1] if i%2 else rows, sibling_ticks=[1, 20]))
    return runs


TARGET = 'AMD Ryzen 9 9900X 12-Core Processor'


class Controls(unittest.TestCase):
    def test_target_and_cell_activity(self):
        runs = fixture()
        self.assertFalse(qualify.summarize(runs, 3, 'different')['qualified'])
        for run in runs:
            run['rows'][0]['sibling_ns'] = run['rows'][0]['ns']
        self.assertFalse(qualify.summarize(runs, 3, TARGET)['qualified'])

    def test_idle_boundary_and_order(self):
        runs = fixture()
        self.assertTrue(qualify.summarize(runs, 3, TARGET)['qualified'])
        runs[1]['rows'].reverse()
        with self.assertRaises(ValueError):
            qualify.summarize(runs, 3, TARGET)

    def test_rejections(self):
        for key, value, reason in [('before', 0, 'migration'), ('after', 1, 'migration'),
                                   ('ns', 0, 'clock'), ('running', 1, 'multiplexed'),
                                   ('cycles', 0, 'missing'), ('error', 13, 'errno:13')]:
            runs = fixture()
            for run in runs:
                run['rows'][0][key] = value
            result = qualify.summarize(runs, 3, TARGET)
            self.assertEqual(result['rejected'], {reason: 12})
            self.assertFalse(result['qualified'])

    def test_uncontrolled_sibling(self):
        for ticks in ([0, 0], [2, 20]):
            runs = fixture()
            for run in runs[:4]:
                run['sibling_ticks'] = ticks
            self.assertFalse(qualify.summarize(runs, 3, TARGET)['qualified'])

    def test_bad_scaling_counts_and_noise(self):
        for key, limit in [('cycles', 12), ('instructions', 12), ('cycles', 4)]:
            runs = fixture()
            for run in runs[:limit]:
                next(r for r in run['rows'] if r['n'] == 1000000 and r['chain'])[key] *= 2
            self.assertFalse(qualify.summarize(runs, 3, TARGET)['qualified'])

    def test_real_fallback(self):
        report = qualify.collect(min(os.sched_getaffinity(0)), True)
        self.assertFalse(report['summary']['qualified'])
        self.assertEqual(len(report['summary']['observational_thread_time']), 3)
        self.assertEqual(report['control'].count('add    '), 16)
        self.assertEqual(report['control'].count('dec    '), 2)


class Corpus(unittest.TestCase):
    def test_manifest(self):
        data = json.loads((qualify.HERE/'corpus.json').read_text())
        self.assertEqual(set(data['candidates']), set(corpus.ENTRIES))
        self.assertEqual(len(data['candidates']), 24)
        self.assertEqual(data['generator'], qualify.trial.digest((qualify.HERE/'split.py').read_bytes()))
        self.assertEqual(data['judge'], qualify.trial.digest((qualify.trial.HERE/'judge.c').read_bytes()))
        self.assertEqual(data['flags'], qualify.trial.FLAGS)

    def test_holdout_split_with_dummy_seed(self):
        for kind in split.AXES:
            a, b = {'port': (1, 2), 'latency': (1, 2), 'front': (0, 7), 'forward': (0, 128)}[kind]
            pairs = split.pairs(kind, bytes(32))
            self.assertEqual(len(pairs), 20)
            self.assertEqual(len({v for pair in pairs for v in pair}), 40)
            for left, right in pairs:
                self.assertEqual(left[:-1], right[:-1])
                self.assertEqual((left[-1], right[-1]), (a, b))
            train = set(split.contexts(kind))
            hold = split.contexts(kind, bytes(32))
            self.assertEqual(len(train), 32)
            self.assertEqual(len(set(hold)), 20)
            self.assertTrue(train.isdisjoint(hold))
            self.assertEqual(hold, split.contexts(kind, bytes(32)))
            self.assertNotEqual(hold, split.contexts(kind, bytes(range(32))))
            with self.assertRaises(ValueError):
                split.contexts(kind, b'')
