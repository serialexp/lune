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
