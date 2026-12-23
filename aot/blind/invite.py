"""One manual request, using the v1 cohort's CLI profiles."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
from datetime import datetime, timezone

import feedback
import trial

SYSTEM = 'Solve the task in the supplied packet. Return your submission as text.'
PREFIX = ('Text-only submission. No tools. Respond directly with the requested file '
          'as a fenced code block and brief notes.\n\n')
PROVIDERS = ('claude', 'agy', 'grok', 'codex')
DENY = [f'{action}(*)' for action in ('command', 'read_file', 'write_file',
                                      'read_url', 'execute_url', 'download_url', 'mcp')]


def request(provider, work, extra=""):
    packet = trial.packet()
    if {k: trial.digest(v) for k, v in packet.items()} != {
        'TASK.md': '5c048175ee342feea2d8644cc3fbe5068a486f4240b9d074157b484f2cec7062',
        'codec.h': '8066df87dc4536d64dacf1d81798076630a4ee6541474d7c8500e6234e57cc4c',
    }:
        raise ValueError('v1 packet changed; use a new cohort')
    prompt = 'TASK.md\n\n' + packet['TASK.md'].decode() + '\ncodec.h\n\n' + packet['codec.h'].decode()
    prompt += extra
    if provider in ('agy', 'grok'):
        prompt = PREFIX + prompt
    env = {}
    if provider == 'claude':
        for name, data in packet.items():
            (work / name).write_bytes(data)
        env['CLAUDE_CODE_DISABLE_AUTO_MEMORY'] = '1'
        args = ['claude', '-p', '--safe-mode', '--restricted', '--strict-mcp-config',
                '--no-session-persistence', '--output-format', 'json',
                '--system-prompt', SYSTEM, '--tools', '']
    elif provider == 'agy':
        settings = {'toolPermission': 'strict', 'permissions': {'deny': DENY}}
        args = ['agy', '--disable-slash-commands', '--settings', json.dumps(settings),
                '--output-format', 'stream-json', '--print-timeout', '12m', '--print', prompt]
    elif provider == 'grok':
        args = ['grok', '--no-memory', '--no-subagents', '--disable-web-search',
                '--tools', 'AskUserQuestion', '--deny', '*', '--permission-mode',
                'dontAsk', '--verbatim', '--output-format', 'stream-json', '-p', prompt]
    elif provider == 'codex':
        # Mirror the accepted second run, not the first run with global rules.
        args = ['bwrap', '--bind', '/', '/', '--ro-bind', '/dev/null',
                str(Path.home() / '.codex/AGENTS.md'), '--tmpfs', str(Path.home() / 'Projects'),
                '--chdir', str(work), '--', 'codex', 'exec', '--ignore-user-config',
                '--ignore-rules', '--skip-git-repo-check', '--ephemeral', '--sandbox', 'read-only']
        for feature in ('memories', 'shell_tool', 'shell_snapshot', 'hooks', 'multi_agent', 'skill_search'):
            args += ['--disable', feature]
        args += ['--enable', 'skip_host_skill_discovery', '-c', 'web_search="disabled"',
                 '-c', 'project_doc_max_bytes=0', '-c',
                 f'developer_instructions="{SYSTEM} Do not use tools."', '--json', '-']
    else:
        raise ValueError(provider)
    return prompt, args, env


def response(provider, stream):
    # Keep only the final answer and provenance, never internal reasoning deltas.
    answer = model = session = None
    for line in iter(lambda: stream.readline(4 * trial.LIMIT + 1), b''):
        if len(line) > 4 * trial.LIMIT:
            raise ValueError('oversized CLI event')
        event = json.loads(line)
        if provider == 'codex':
            session = event.get('thread_id', session)
            item = event.get('item', {})
            if item.get('type') not in (None, 'agent_message', 'error', 'reasoning'):
                raise ValueError('unexpected Codex action')
            if event.get('type') == 'item.completed' and item.get('type') == 'agent_message':
                answer = item['text']
        elif provider == 'agy':
            session = event.get('conversation_id', session)
            step = event.get('step_update', {})
            if step.get('step_type') not in (None, 'user_input', 'agent_response'):
                raise ValueError('unexpected Antigravity action')
            if event.get('event') == 'result' and not event['result'].get('error'):
                session = event['result'].get('conversation_id', session)
                answer = event['result']['response']
        else:
            session = event.get('session_id', session)
            model = event.get('model', model)
            if event.get('modelUsage'):
                model = list(event['modelUsage'])
            if event.get('type') == 'result' and not event.get('is_error'):
                answer = event['result']
            if event.get('type') in ('tool_use', 'tool_result') or any(
                isinstance(block, dict) and block.get('type') in ('tool_use', 'tool_result')
                for block in event.get('message', {}).get('content', [])
            ):
                raise ValueError('unexpected tool use')
    if not isinstance(answer, str) or not answer.strip():
        raise ValueError('no completed answer')
    return answer, model, session


def invite(provider, root, *, revise=False):
    root.mkdir(mode=0o700, exist_ok=True)
    if root.is_symlink() or root.stat().st_mode & 0o077:
        raise ValueError('private results directory required')
    extra = feedback.revision(provider, root) if revise else ""
    run = Path(tempfile.mkdtemp(prefix=provider + '-', dir=root))
    print(run, flush=True)
    with tempfile.TemporaryDirectory(prefix='codec-', dir='/tmp') as tmp:
        work = Path(tmp)
        prompt, args, overrides = request(provider, work, extra)
        (run / 'prompt.txt').write_text(prompt)
        version = subprocess.check_output([provider, '--version'], cwd=work, text=True).strip()
        meta = {'round': 2 if revise else 1, 'provider': provider, 'version': version, 'utc': datetime.now(timezone.utc).isoformat(),
                'argv': ['<prompt>' if arg == prompt else arg for arg in args],
                'env_overrides': overrides, 'status': 'attempted', 'cwd': tmp}
        record = run / 'run.json'
        record.write_text(json.dumps(meta, indent=2))
        with tempfile.TemporaryFile() as stream:
            feed = {'stdin': subprocess.DEVNULL} if prompt in args else {'input': prompt.encode()}
            try:
                subprocess.run(args, cwd=work, env={**os.environ, **overrides}, check=True,
                               stdout=stream, timeout=1800, **feed)
            except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as exc:
                # Grok and agy take the entire private prompt on argv.
                meta['status'] = ('timeout' if isinstance(exc, subprocess.TimeoutExpired)
                                  else f'exit {exc.returncode}')
                record.write_text(json.dumps(meta, indent=2))
                raise RuntimeError(f"{provider}: {meta['status']}; see {run}") from None
            stream.seek(0)
            answer, model, session = response(provider, stream)
        (run / 'answer.md').write_text(answer)
        meta.update(status='unscored; review isolation and source', model=model, session=session)
        record.write_text(json.dumps(meta, indent=2))
    return run


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('provider', choices=PROVIDERS)
    parser.add_argument('--revise', action='store_true', help='include only this entrant’s v1 baseline evidence')
    args = parser.parse_args()
    invite(args.provider, Path.home() / 'Projects/codec-trial-runs', revise=args.revise)
