from pathlib import Path
import tempfile
import unittest

import calibrate as cal


def pair(kind, op, count, cycles, context=0):
    arms = [dict(kind=kind, spec=[op, count, 0, v], address=64,
                 instructions=2+(count*v if kind == 'port' else count), cycles_per_trip=value)
            for v, value in enumerate(cycles, 1)]
    return dict(context=context, arms=arms)


def memory(delta, gap=0, offset=0):
    return dict(context=0, median_a_over_b=7, ci95=[6, 8], arms=[
        dict(kind='forward', spec=[[8, 4, delta], gap, offset, shift], cycles_per_trip=value)
        for shift, value in [(0, 7), (128, 1)]])


class Constraints(unittest.TestCase):
    def test_lag_and_demand_are_not_additive(self):
        rows = [pair('latency', 'add', 16, [16, 99]), pair('port', 'add', 8, [99, 4], 1)]
        form = cal.fit_registers(rows)['add']
        self.assertEqual(form['dst_to_dst_cycles']['center'], 1)
        self.assertEqual(form['eight_lane_cycles_per_op']['center'], .25)
        self.assertEqual(cal.estimate(form, 16, 2)['center'], 4)
        self.assertEqual(cal.estimate(form, 16, 8)['center'], 8)
        self.assertEqual(form['chain_contexts'], [0])
        self.assertEqual(form['stream_contexts'], [1])
        self.assertIsNone(form['source_to_dst_cycles'])

    def test_ambiguous_resource_and_unknown_form(self):
        rows = [pair('latency', 'imul', 8, [24, 12]), pair('port', 'imul', 8, [3, 6.1], 1),
                pair('port', 'xor', 8, [2, 4], 2), pair('latency', 'ror', 8, [8, 4], 3)]
        forms = cal.fit_registers(rows)
        self.assertEqual(forms['imul']['resource_status'], 'recurrence-compatible')
        self.assertEqual(cal.estimate(forms['imul'], 16, 2), dict(low=6, center=6, high=6.1))
        self.assertIsNone(cal.estimate(forms['xor'], 16, 2))
        self.assertIsNone(cal.estimate(forms['ror'], 16, 2))
        self.assertEqual(cal.estimate(forms['ror'], 16, 8)['center'], 8)
        for depth in (0, 1, 3):
            with self.assertRaises(ValueError):
                cal.estimate(forms['imul'], 16, depth)
        with self.assertRaisesRegex(ValueError, 'unknown form'):
            cal.shape(pair('latency', 'div', 8, [1, 2])['arms'][0])

    def test_geometry_and_program_gaps(self):
        for args, expected in [((8, 8, 0), 'exact'), ((8, 4, 0), 'contained-start'),
                               ((8, 4, 4), 'contained-offset'), ((8, 4, 5), 'partial'),
                               ((1, 8, -2), 'partial'), ((1, 8, -8), 'disjoint'), ((1, 8, 1), 'disjoint')]:
            self.assertEqual(cal.geometry(*args), expected)
        groups = cal.forwarding([memory(2), memory(2, offset=32), memory(2, 4), memory(0)])
        self.assertEqual([len(g['placements']) for g in groups], [1, 2, 1])
        self.assertTrue(all(g['lag'] is None and g['replay'] is None for g in groups))
        bad = memory(2)
        bad['arms'][1]['spec'][2] = 32
        with self.assertRaisesRegex(ValueError, 'unmatched'):
            cal.forwarding([bad])

    def test_identical_support_and_transfer(self):
        rows = [pair('latency', 'add', 8, [8, 4]), pair('port', 'xor', 8, [2, 4], 1), memory(2)]
        result = cal.audit(dict(contexts=rows, null_a=dict(instruction=1)), cal.fit_registers(rows))
        self.assertEqual(result['total_arms'], 6)
        self.assertEqual(result['modeled']['arms'], 2)
        self.assertEqual(result['not_fit_inputs']['arms'], 1)
        self.assertEqual(result['not_fit_inputs']['null_a_median_ape'], 1.5)
        self.assertIsNone(result['by_class']['forward']['modeled'])

    def test_reject_stale_profile(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d)/'measured.json'
            path.write_bytes(b'{}')
            with self.assertRaisesRegex(ValueError, 'digest'):
                cal.build(path)
