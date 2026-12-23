import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import invite


class InviteTests(unittest.TestCase):
    def test_one_request_per_manual_invocation(self):
        events = {
            'codex': [{'type': 'thread.started', 'thread_id': 'id'},
                      {'type': 'item.completed', 'item': {'type': 'agent_message', 'text': 'source'}}],
            'agy': [{'event': 'step_update', 'step_update': {'step_type': 'agent_response'}},
                    {'event': 'result', 'result': {'response': 'source', 'conversation_id': 'id'}}],
            'claude': [{'type': 'result', 'result': 'source', 'session_id': 'id'}],
            'grok': [{'type': 'system', 'session_id': 'id'}, {'type': 'result', 'result': 'source'}],
        }
        for provider in invite.PROVIDERS:
            with self.subTest(provider=provider), tempfile.TemporaryDirectory() as tmp:
                def simulate(args, *, cwd, stdout, **kwargs):
                    self.assertEqual(args[0], 'bwrap' if provider == 'codex' else provider)
                    self.assertNotIn('--resume', args)
                    self.assertEqual(sorted(p.name for p in cwd.iterdir()),
                                     ['TASK.md', 'codec.h'] if provider == 'claude' else [])
                    prompt = args[-1] if provider in ('grok', 'agy') else kwargs['input'].decode()
                    for data in invite.trial.packet().values():
                        self.assertIn(data.decode(), prompt)
                    self.assertNotIn('judge.c', prompt)
                    for event in events[provider]:
                        stdout.write(json.dumps(event).encode() + b'\n')

                with patch('invite.subprocess.check_output', return_value='version'), \
                     patch('invite.subprocess.run', side_effect=simulate) as launch:
                    run = invite.invite(provider, Path(tmp))
                launch.assert_called_once()
                self.assertEqual((run / 'answer.md').read_text(), 'source')
                self.assertEqual(json.loads((run / 'run.json').read_text())['session'], 'id')
                self.assertFalse((run / 'entry.c').exists())

    def test_changed_packet_never_launches(self):
        with patch('invite.trial.packet', return_value={'TASK.md': b'changed'}):
            with self.assertRaisesRegex(ValueError, 'packet changed'):
                invite.request('grok', Path('.'))

    def test_no_partial_or_tool_assisted_submissions(self):
        for provider, event in (
            ('codex', {'item': {'type': 'command_execution'}}),
            ('agy', {'step_update': {'step_type': 'run_command'}}),
            ('grok', {'type': 'tool_use'}),
            ('claude', {'type': 'result', 'result': 'partial', 'is_error': True}),
        ):
            with self.assertRaises(ValueError):
                invite.response(provider, io.BytesIO(json.dumps(event).encode()))

    def test_private_revision(self):
        data = b'original'
        sha = invite.trial.digest(data)
        row = {'callable_ns': 2, 'median_ns': dict.fromkeys(invite.trial.MODES, 1)}
        info = {'entry_sha256': sha, 'seed': 987654321, 'disassembly': 'my code',
                'scores': dict.fromkeys(invite.trial.ROUNDS, row)}
        with tempfile.TemporaryDirectory() as tmp, patch.dict(invite.feedback.COHORT, {
                'agy': ('own', 'entry.c', sha)}):
            root = Path(tmp)
            folder = root / 'own'
            folder.mkdir()
            (folder / 'entry.c').write_bytes(data)
            for i in range(1, 6):
                (folder / f'score-{i}.json').write_text(json.dumps(info))
            prompt = invite.feedback.revision('agy', root)
            self.assertIn('original', prompt)
            self.assertIn('my code', prompt)
            self.assertNotIn('987654321', prompt)
            info['entry_sha256'] = 'other'
            (folder / 'score-5.json').write_text(json.dumps(info))
            with self.assertRaises(ValueError):
                invite.feedback.revision('agy', root)
            (folder / 'entry.c').write_bytes(b'other')
            with self.assertRaisesRegex(ValueError, 'source'):
                invite.feedback.revision('agy', root)

    def test_timeout_does_not_print_private_prompt(self):
        with tempfile.TemporaryDirectory() as tmp, \
             patch('invite.subprocess.check_output', return_value='version'), \
             patch('invite.subprocess.run', side_effect=invite.subprocess.TimeoutExpired(['private'], 1800)):
            with self.assertRaisesRegex(RuntimeError, 'grok: timeout') as error:
                invite.invite('grok', Path(tmp))
            self.assertNotIn('private', str(error.exception))
            record = next(Path(tmp).glob('*/run.json'))
            self.assertEqual(json.loads(record.read_text())['status'], 'timeout')
