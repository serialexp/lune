from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import tempfile
import unittest

import evidence
import qualify
from test_cost import fixture
from test_timed import sample
import timed


def batch(reject=0):
    manifest = dict(image='public', environment={'model name': qualify.TARGET},
                    cases=[dict(entry=256, instructions=4)]*2, context_rounds=[[0]]*24)
    runs = []
    for i in range(24):
        for j in timed.order(0, i):
            row = sample(j, ticks=(1, 1) if i < reject and j == 1 else (0, 1))
            row.update(context=0, repetition=i)
            row['rows'][1]['cycles'] = 100*i+j+1
            runs.append(row)
    return manifest, runs


def replay(m, runs, tail=b''):
    raw = b''.join(json.dumps(r).encode()+b'\n' for r in runs)+tail
    return evidence.replay(BytesIO(raw), m, sha256(raw).hexdigest())


class Evidence(unittest.TestCase):
    def test_reservation_contract(self):
        partition = {'cpuset.cpus.partition': 'isolated', 'cpuset.cpus.effective': '3,15',
                     'cpuset.cpus.exclusive.effective': '3,15'}
        others = dict.fromkeys(('user.slice', 'system.slice', 'init.scope'), '0-2,4-14,16-23')
        valid = dict(unit='mahina-cost.service', affinity=[3], partition=partition, other_cpus=others)
        evidence.check_reservation(valid)
        for bad in (None, {}, dict(valid, affinity=[3, 15]), dict(valid, unit='other.service'),
                    dict(valid, other_cpus={}), dict(valid, other_cpus={**others, 'init.scope': '0-23'}),
                    *(dict(valid, partition={**partition, key: 'invalid'}) for key in partition)):
            with self.assertRaisesRegex(ValueError, 'reservation'):
                evidence.check_reservation(bad)

    def test_pair_filter_and_canonical_order(self):
        m, runs = batch(12)
        summaries, pairs = replay(m, runs)
        self.assertEqual(summaries[0]['clean_pairs'], 12)
        self.assertEqual(pairs, [[(i*100+1, i*100+2) for i in range(12, 24)]])
        for m['image'] in ('interactions', 'operands'):
            self.assertIsNone(replay(m, runs)[1])
        with self.assertRaisesRegex(ValueError, 'insufficient'):
            replay(*batch(13))

    def test_reject_bad_records(self):
        for field in ('context', 'repetition', 'entry', 'index', 'page'):
            m, runs = batch()
            runs[0][field] = 7
            with self.assertRaisesRegex(ValueError, 'identity'):
                replay(m, runs)
        for key, value in [('instructions', 1), ('before', 2), ('running', 0), ('rejected', 'sibling'), ('n', 1)]:
            m, runs = batch()
            runs[0]['rows'][0][key] = value
            with self.assertRaises(ValueError):
                replay(m, runs)
        m, runs = batch()
        with self.assertRaisesRegex(ValueError, 'truncated'):
            replay(m, runs[:-1])
        with self.assertRaisesRegex(ValueError, 'extra'):
            replay(m, runs, b'x')

    def test_archive_pin_and_clock_replay(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d)/'clock.json'
            path.write_bytes(b'{}')
            with self.assertRaisesRegex(ValueError, 'digest'):
                evidence.verify(Path(d))
        runs = fixture()*4
        summary = qualify.summarize(runs, 3, qualify.TARGET)
        clock = dict(target=qualify.TARGET, forced_fallback=False, runs=runs,
                     environment={'cpu': 3, 'topology/thread_siblings_list': '3,15', 'model name': qualify.TARGET},
                     summary=json.loads(json.dumps(summary)),
                     source=sha256((qualify.HERE/'clock.c').read_bytes()).hexdigest(),
                     measurement=sha256((qualify.HERE/'measure.h').read_bytes()).hexdigest())
        evidence.controls(clock)
        runs[0]['rows'][0]['error'] = 13
        with self.assertRaisesRegex(ValueError, 'inconsistent'):
            evidence.controls(clock)
