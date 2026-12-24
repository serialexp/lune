from hashlib import sha256
from pathlib import Path
import tempfile
import unittest

import optimize
from path_score import DependencyScore, Paths, Profile, packed_paths, ryzen
import roundtrip
import roundtrip_model
from selection import Candidate, InstructionCount, Score, Unsupported, evaluate, select


def graph(c):
    return dict(binary=c.key, body_range=(0, 1), operations=[dict(encoding='90')])


class SelectionTests(unittest.TestCase):
    def test_swappable_models_and_band(self):
        calls = []
        def verify(c):
            calls.append(c.key)
            return graph(c)

        def other(g):
            return Score(float(g['binary']), 'example')

        entries = [Candidate(k, '') for k in ('3', '1', '2')]
        results = evaluate(entries, verify, {'count': InstructionCount(), 'other': other})
        self.assertEqual(calls, ['3', '1', '2'])
        self.assertEqual([r.binary for r in select(results['count'], 0).shortlist], ['1', '2', '3'])
        self.assertEqual([r.binary for r in select(results['other'], 1).shortlist], ['1', '2'])

    def test_fail_closed(self):
        entry = Candidate('one', '')
        def reject(c):
            raise ValueError('rejected by verifier')
        with self.assertRaisesRegex(ValueError, 'verifier'):
            evaluate([entry], reject, {'unused': lambda _: self.fail()})
        for inputs in ([], [entry, entry], [Candidate('../bad', '')],
                       [Candidate(str(i), '') for i in range(65)]):
            with self.assertRaises(ValueError):
                evaluate(inputs, graph, {'count': InstructionCount()})
        for value in (float('nan'), float('inf'), -1):
            with self.assertRaises(ValueError):
                select([], value)
            with self.assertRaises(ValueError):
                Score(value, 'bad')

    def test_unknown_not_ranked(self):
        scorer = DependencyScore(Profile(4, {}, {}, 'test'), lambda _: Paths('missing', (8, True)))
        records = evaluate([Candidate('one', '')], graph, {'model': scorer})['model']
        result = select(records, 1)
        self.assertFalse(result.shortlist)
        self.assertIsInstance(result.unsupported[0].score, Unsupported)

    def test_frozen_parity(self):
        if not (roundtrip.ROOT/'isolated-readers-v1').is_dir():
            self.skipTest('calibration evidence not installed')
        scorer = DependencyScore(ryzen(roundtrip.ROOT), packed_paths)
        frozen = roundtrip_model.freeze(roundtrip.ROOT)['predictions']
        for key, trace in roundtrip.graphs().items():
            self.assertEqual(scorer(trace).estimate, frozen[key]['estimates']['combined'])

    def test_generate_verify_emit(self):
        entries = list(optimize.candidates())
        self.assertEqual(len({c.code for c in entries}), 48)
        self.assertEqual(len({c.key for c in entries}), 48)
        sample = [entries[0], next(c for c in entries if 'rebuild-reg-early-vzu0' in c.key)]
        scorer = InstructionCount()
        records = evaluate(sample, optimize.verify, {'count': scorer})['count']
        self.assertEqual([r.instructions for r in records], [36, 43])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)/'out'
            report = optimize.emit(root, select(records, 0), scorer, 0, None)
            self.assertEqual(report['shortlist'], [sample[0].key])
            for r in report['candidates']:
                data = (root/r['key']/'entry.S').read_bytes()
                self.assertEqual(sha256(data).hexdigest(), r['source'])
            with self.assertRaises(FileExistsError):
                optimize.emit(root, select(records, 0), scorer, 0, None)
