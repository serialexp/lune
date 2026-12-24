from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch, call

import probes
import qualify
import runner
import timed
from test_cost import fixture


ENV = {'manufacturer': 'Amazon EC2', 'instance': 'c8a.large', 'machine': 'x86_64',
       'vendor_id': 'AuthenticAMD', 'cpu family': '26', 'model name': 'AMD EPYC fixture',
       'model': '2', 'stepping': '0', 'online': '0-1', 'cpu': 1, 'topology/thread_siblings_list': '1'}


def controls(error=0):
    runs = fixture()*4
    for run in runs:
        run.pop('sibling_ticks', None)
        run['steal_ticks'] = [0, 5]
        for row in run['rows']:
            row.update(before=1, after=1, sibling_ns=-1, error=error)
    summary = qualify.summarize(runs, 1, ENV['model name'], target=qualify.C8A)
    return dict(environment=ENV, target=qualify.C8A, forced_fallback=False, runs=runs, summary=summary)


class Runner(unittest.TestCase):
    def test_machine_and_topology(self):
        qualify.check_c8a(ENV)
        for key, value in [('manufacturer', None), ('instance', 'c7a.large'), ('cpu family', '25'),
                           ('model name', qualify.TARGET), ('online', '0-3'), ('cpu', 0),
                           ('topology/thread_siblings_list', '0-1'), ('topology/thread_siblings_list', None)]:
            with self.assertRaises(ValueError):
                qualify.check_c8a({**ENV, key: value})

    def test_guest_accounting(self):
        report = controls()
        self.assertTrue(report['summary']['qualified'])
        row = report['runs'][0]['rows'][0]
        self.assertEqual(qualify.screen(row, 1, [0, 5]), 'sibling')
        for ticks in ([0, 0], [1, 50], [-1, 10]):
            self.assertEqual(qualify.screen(row, 1, ticks, guest=True), 'guest_accounting')
        self.assertEqual(qualify.screen(dict(row, running=1), 1, [0, 5], guest=True), 'multiplexed')
        with patch.object(Path, 'read_text', return_value='cpu1 5 4 3 2 1 0 0 1 5 1\n'):
            self.assertEqual(qualify.ticks(1, None), (1, 16))
            with self.assertRaises(ValueError):
                qualify.ticks(0, None)

    def test_real_no_sibling_fallback(self):
        cpu = min(os.sched_getaffinity(0))
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            case = probes.build(root, timed=True)['cases'][0]
            expected = probes.reference(case['kind'], case['spec'], timed.TRIPS)
            run = timed.observe(root/'probes', 0, case, expected, cpu, None, True)
            self.assertIn('steal_ticks', run)
            self.assertNotIn('sibling_ticks', run)
            for row in run['rows']:
                self.assertEqual(row['sibling_ns'], -1)
                self.assertTrue(row['rejected'].startswith('errno:'))

    def test_native_guest_control_fallback(self):
        if 1 not in os.sched_getaffinity(0):
            self.skipTest('CPU 1 unavailable')
        with patch.object(qualify, 'environment', return_value=ENV):
            report = qualify.collect(1, True, target=qualify.C8A)
        self.assertFalse(report['summary']['qualified'])
        self.assertEqual(len(report['summary']['observational_thread_time']), 3)
        for run in report['runs']:
            self.assertIn('steal_ticks', run)
            self.assertTrue(all(row['sibling_ns'] == -1 and row['error'] for row in run['rows']))

    def test_full_contract_covers_generated_images(self):
        report = runner.profile('full', controls(), {})
        rules = {r['measurement']: r['value'] for r in report['contract']['rules']}
        self.assertEqual(set(runner.CONTEXTS), set(probes.IMAGES))
        for name, generate in probes.IMAGES.items():
            self.assertEqual(2*rules[name+'.sufficient'], len(list(generate())))

    def test_full_gate(self):
        for suite, error in [('clock', 0), ('full', 13), ('full', 0)]:
            clock = controls(error)
            with (tempfile.TemporaryDirectory() as d, patch.object(qualify, 'environment', return_value=ENV),
                  patch.object(os, 'sched_getaffinity', return_value={0, 1}),
                  patch.object(os, 'sched_setaffinity') as affinity,
                  patch.object(qualify, 'collect', return_value=clock) as measure,
                  patch.object(timed, 'collect') as collect, redirect_stdout(io.StringIO())):
                collect.side_effect = [dict(contexts=[dict(sufficient_pairs=True, clean_pairs=24)]*n)
                                       for n in (128, 128, 32)]
                root = Path(d)/'results'
                runner.run(root, suite)
                measure.assert_called_once_with(1, False, 48, target='c8a.large')
                self.assertEqual(affinity.call_args_list, [call(0, {0}), call(0, {0, 1})])
                expected = ['public', 'interactions', 'operands'] if suite == 'full' and not error else []
                self.assertEqual(collect.call_args_list, [call(root/name, 1, image=name, clock=clock)
                                                          for name in expected])
                report = json.loads((root/'profile.json').read_text())
                counts = {m['name']: m['value'] for m in report['measurements']}
                self.assertEqual(counts['clock.counter_errors'], 288 if error else 0)
                self.assertEqual(all(counts[r['measurement']] >= r['value'] for r in report['contract']['rules']),
                                 not error)
                self.assertTrue((root/'clock.json').exists())

    def test_stale_or_failed_clock(self):
        with tempfile.TemporaryDirectory() as d, patch.object(qualify, 'environment', return_value=ENV):
            for clock in (controls(1), dict(controls(), environment=dict(ENV, stepping='1')),
                          dict(controls(), forced_fallback=True), dict(controls(), target=qualify.TARGET)):
                with self.assertRaisesRegex(ValueError, 'matching qualified'):
                    timed.collect(Path(d)/'out', 1, clock=clock)
