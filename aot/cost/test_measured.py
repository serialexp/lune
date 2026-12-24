from random import Random
from statistics import median, quantiles
import unittest
from unittest.mock import patch

import measured


class Measured(unittest.TestCase):
    def test_bootstrap_matches_direct_resampling(self):
        for n in (12, 23, 24):
            data = sorted((i*i+2)/(i+1) for i in range(n))
            rng = Random(123456789)
            draws = [median(rng.choice(data) for _ in range(n)) for _ in range(10000)]
            cuts = quantiles(draws, n=40, method='inclusive')
            self.assertEqual(measured.interval(data[::-1]), (cuts[0], cuts[-1]))
        for n in (11, 25):
            with self.assertRaises(ValueError):
                measured.interval([1]*n)

    def test_paired_not_independent(self):
        cases = [dict(kind='latency', instructions=10)]*2
        pairs = [(1, 1), (20, 10), (100, 100)]*8
        row = measured.compare(0, cases, pairs)
        self.assertEqual(row['median_a_over_b'], 1)
        self.assertEqual(row['faster'], 'tie')
        a, b = row['arms']
        self.assertEqual(a['cycles_per_trip']/b['cycles_per_trip'], 2)
        self.assertEqual(a['cycles_per_body_op'], a['cycles_per_trip']/8)
        self.assertEqual(measured.interval([2]*23), (2, 2))

    def test_ties_include_endpoints(self):
        for lo, hi, result in [(.9, .97, 'tie'), (1.03, 1.2, 'tie'), (.8, .96, 'A'), (1.04, 2, 'B')]:
            self.assertEqual(measured.ordering(lo, hi), result)

    def test_overlap_byte_ranges(self):
        for delta, shift, result in [(-8, 0, 0), (-7, 0, 1), (0, 0, 1), (1, 0, 0), (-2, 128, 0)]:
            case = dict(kind='forward', spec=((1, 8, delta), 0, 0, shift))
            self.assertEqual(measured.overlap(case), result)

    def test_null_a_interior_boundary_and_degeneracy(self):
        self.assertEqual(measured.nnls([(2, 0, 4), (3, 1, 11), (4, 1, 13)]), (2, 5))
        self.assertEqual(measured.nnls([(1, 0, 3), (1, 1, 1)]), (2, 0))
        self.assertEqual(measured.nnls([(1, 1, 3), (2, 1, 1)]), (0, 2))
        with self.assertRaisesRegex(ValueError, 'unidentified'):
            measured.nnls([(4, 0, 1)])

    def test_no_diagnostic_or_incomplete_fit(self):
        for image, n in [('interactions', 128), ('public', 127)]:
            m = dict(image=image, cases=[{}]*256)
            with patch('evidence.verify', return_value=(m, [[]]*n)), self.assertRaises(ValueError):
                measured.build(None)
