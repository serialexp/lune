import base64
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import isolated as iso
import qualify
import timed


class Reservation(unittest.TestCase):
    def test_partition_and_other_masks(self):
        files = {Path('/proc/self/cgroup'): '0::/mahina-cost.service',
                 iso.GROUP/'cpuset.cpus.partition': 'isolated',
                 iso.GROUP/'cpuset.cpus.exclusive.effective': '3,15',
                 iso.GROUP/'cpuset.cpus.effective': '3,15',
                 iso.CG/'cpuset.cpus.isolated': '3,15'}
        for name in ('user.slice', 'system.slice', 'init.scope'):
            files[iso.CG/name/'cpuset.cpus.effective'] = '0-2,4-14,16-23'
        with (patch.object(Path, 'read_text', lambda p: files[p]),
              patch.object(iso.os, 'sched_getaffinity', return_value={3}) as affinity):
            self.assertEqual(iso.verify()['affinity'], [3])
            for path in list(files):
                with patch.dict(files, {path: 'unexpected'}), self.assertRaises(ValueError):
                    iso.verify()
            affinity.return_value = {3, 15}
            with self.assertRaises(ValueError):
                iso.verify()

    def test_transient_service(self):
        cmd = iso.command(Path('/tmp/unused'), 1000)
        self.assertIn('--uid=1000', cmd)
        self.assertIn('--slice=-.slice', cmd)
        self.assertIn('--collect', cmd)
        self.assertIn('--wait', cmd)
        self.assertIn('RuntimeMaxSec=13min', cmd)
        self.assertIn('CPUAffinity=3', cmd)
        self.assertIn('AllowedCPUs=3,15', cmd)
        self.assertIn('ExecStartPre=+/usr/bin/tee /sys/fs/cgroup/mahina-cost.service/cpuset.cpus.partition', cmd)
        data, = [s.split('=', 1)[1] for s in cmd if s.startswith('StandardInputData=')]
        self.assertEqual(base64.b64decode(data), b'isolated\n')

    def test_launch_checks_release_even_on_error(self):
        with (tempfile.TemporaryDirectory() as d, patch.object(iso, 'check_host'),
              patch.object(iso, 'check_free') as free, patch.object(subprocess, 'run') as launch):
            root = Path(d)/'out'
            launch.side_effect = subprocess.CalledProcessError(1, 'systemd-run')
            with self.assertRaises(subprocess.CalledProcessError):
                iso.launch(root)
            self.assertEqual(free.call_count, 2)
            free.side_effect = ValueError('already reserved')
            with self.assertRaisesRegex(ValueError, 'already reserved'):
                iso.launch(root)
            self.assertEqual(launch.call_count, 1)

    def test_clock_gate_and_complete_images(self):
        for qualified in (False, True):
            clock = dict(target=qualify.TARGET, environment={}, forced_fallback=False,
                         summary=dict(qualified=qualified))
            with (tempfile.TemporaryDirectory() as d, patch.object(iso, 'check_host'),
                  patch.object(iso, 'verify', return_value={}), patch.object(qualify, 'environment', return_value={}),
                  patch.object(qualify, 'collect', return_value=clock), patch.object(timed, 'collect') as collect,
                  redirect_stdout(io.StringIO())):
                root = Path(d)/'run'
                if qualified:
                    collect.side_effect = [dict(contexts=[dict(sufficient_pairs=True, clean_pairs=24)]*n,
                                                hashes={}) for n in (128, 128, 32)]
                    self.assertTrue(iso.measure(root))
                    self.assertEqual(len(json.loads((root/'summary.json').read_text())), 3)
                    self.assertTrue(all(c.kwargs['guard'] is iso.verify for c in collect.call_args_list))
                else:
                    with self.assertRaisesRegex(ValueError, 'qualify'):
                        iso.measure(root)
                    collect.assert_not_called()
                    self.assertFalse((root/'summary.json').exists())
                self.assertTrue((root/'clock.json').exists())
