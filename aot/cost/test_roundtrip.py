from pathlib import Path
from hashlib import sha256
import struct
import tempfile
import unittest

import roundtrip as rt
import roundtrip_model as model
import roundtrip_results as results


class Roundtrip(unittest.TestCase):
    def test_image(self):
        if not (rt.ROOT/'p0-v1').is_dir():
            self.skipTest('public listings not installed')
        with tempfile.TemporaryDirectory() as d:
            rows, _ = rt.build(Path(d))
            self.assertEqual(len(rows), 240)
            self.assertEqual(len({r['entry'] for r in rows}), 16)
            text = (Path(d)/'linked.txt').read_text()
            with self.assertRaisesRegex(ValueError, 'path drift'):
                rt.inspect(text.replace('vpshufb', 'vpxor'), list(rt.cases()))

    def test_checksum(self):
        for n in (1, 2, 17, 255, 256, 257, 50000, 1000000):
            buf = rt.reference(rt.SYNTH, n)
            expected = sum(1+((i & 255) << 24) for i in range(1, n+1)) % 1000000007
            self.assertEqual(struct.unpack_from('<Q', buf, 72+768)[0], expected)
            self.assertEqual(buf[72:114], buf[584:626])

    def test_frozen(self):
        if not (rt.ROOT/'isolated-readers-v1').is_dir():
            self.skipTest('public archives not installed')
        frozen = model.freeze(rt.ROOT)
        self.assertEqual(sha256(model.encode(frozen)).hexdigest(), model.FROZEN)
        self.assertEqual(len(frozen['unsupported']), 8)
        self.assertEqual(len(set(frozen['pairs'])), 120)
        traces = rt.graphs()
        g = traces['bounds-v1/short']
        g['edges'] = [e for e in g['edges'] if e['space'] != 'zf']
        with self.assertRaisesRegex(ValueError, 'consumer'):
            model.features(g)

    def test_unresolved_boundary(self):
        self.assertEqual(results.decision(6, 7, 1), 'unresolved')
        self.assertEqual(results.decision(7, 6, 1), 'unresolved')
        self.assertEqual(results.decision(6, 7.01, 1), 'A')
        self.assertEqual(results.decision(7.01, 6, 1), 'B')

    def test_archive(self):
        if not (rt.ROOT/'isolated-roundtrip-v1').is_dir():
            self.skipTest('whole-loop evidence not installed')
        report = results.report(rt.ROOT)
        self.assertEqual(sum(r['pairs'] for r in report['comparisons']), 2880)
        self.assertEqual(report['decisions']['combined'], dict(correct=65, abstain=1, tie_abstain=54))
        self.assertEqual(report['decisions']['count']['wrong'], 65)
        self.assertEqual(set(report['body_median_ape']), {26, 29, 32, 33, 34})
        self.assertEqual(len({r['features']['binary'] for r in report['candidates'].values()}), 15)
        with self.assertRaisesRegex(ValueError, 'incompatible prediction host'):
            results.reader_results.replay_image(rt.ROOT/'isolated-roundtrip-v1', rt, results.SUMMARY, {})
