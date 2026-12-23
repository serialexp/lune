"""Allowlisted round-one evidence for a single v1 revision request."""
import json
import statistics

import trial

# Bind each provider to the accepted source, not the most recent directory.
COHORT = {
    'claude': ('claude-01', 'entry.c', 'a9f5c7a2d83b7cafb444667551c92499d0ac9d76f7ac26b69279f087604c931e'),
    'agy': ('agy-03', 'entry.c', '72b40759ac0d67b1baab7d5b530adc952b74131f7351623bd8ea14e834d7dd4a'),
    'grok': ('grok-03', 'entry.S', 'a3c61bbca7483fc7e2a1eb937592350b087c294963e32c11d94ce6da9c3fb001'),
    'codex': ('codex-02', 'entry.S', '11c700341b82926ad61f4ff1844dcc0bf3fd75e869f77f37de34e07c8fe85907'),
}


def revision(provider, root):
    folder, name, sha = COHORT[provider]
    path = root / folder
    source = (path / name).read_bytes()
    if trial.digest(source) != sha:
        raise ValueError('unexpected baseline source')
    reports = [json.loads((path / f'score-{i}.json').read_text()) for i in range(1, 6)]
    disassembly = reports[0]['disassembly']
    if any(r['entry_sha256'] != sha or r['disassembly'] != disassembly for r in reports):
        raise ValueError('mismatched baseline report')
    lines = ['\nRound 2. Improve your previous submission under the same contract. '
             'Try to make both scores faster. Return one complete replacement file in a '
             'single fenced code block and brief notes on the changes and tradeoffs. '
             'No tools. Your previous submission passed the correctness checks.',
             'Your measurements: ns per call, median [min, max] across five runs of '
             '13 samples each. Shared host; small differences may be noise.']
    for n in trial.ROUNDS:
        rows = [r['scores'][str(n)] for r in reports]
        lines.append(f'{n} calls:')
        for key in (*trial.MODES, 'callable_ns'):
            x = [row['callable_ns'] if key == 'callable_ns' else row['median_ns'][key] for row in rows]
            lines.append(f'{key}: {statistics.median(x):.3f} [{min(x):.3f}, {max(x):.3f}]')
    return '\n'.join([*lines, f'Your previous {name}:', source.decode(),
                      'Your object disassembly:', disassembly])
