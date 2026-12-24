"""Collect observational public P1 pairs. Never qualifies a clock or fits costs."""
import argparse
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
from statistics import median

import probes
import qualify

PAIRS = 24
MIN_PAIRS = 12
CHAIN = 4_000_000
TRIPS = 1_000_001


def order(context, repetition):
    a = 2*context
    return (a+1, a) if repetition%2 else (a, a+1)


def schedule(count):
    """Move each context back three eighths per round; never split a pair."""
    if not 8 <= count <= 128 or count%8:
        raise ValueError('expected 8 equal context groups, at most 128 contexts')
    rounds = []
    for i in range(PAIRS):
        row = []
        for block in range(8):
            # Stripe adjacent manifest contexts across blocks. Vary neighbours
            # within the block without using a runtime RNG or private seed.
            group = range((block+3*i)%8, count, 8)
            row.extend(sorted(group, key=lambda c: qualify.trial.digest(f'round-v1:{i}:{c}'.encode())))
        rounds.append(row)
    return rounds


def decode(output, index, case, expected, cpu, ticks, *, guest=False):
    chain, probe, identity, payload = output.split(b'\n', 3)
    actual, entry, page = (int(s, 0) for s in identity.split())
    if (actual, entry) != (index, case['entry']) or page <= 0 or page%4096:
        raise ValueError('wrong timed target or page')
    if payload != expected:
        raise ValueError(f'wrong timed state or page: {index}')
    rows = []
    for line, n, control, instructions in ((chain, CHAIN, 1, 18), (probe, TRIPS, 0, case['instructions'])):
        row = dict(zip(qualify.FIELDS, map(int, line.split()), strict=True))
        if (row['n'], row['chain']) != (n, control):
            raise ValueError('wrong batch size or order')
        why = qualify.screen(row, cpu, ticks, guest=guest)
        if not why and abs(row['instructions']/(instructions*n)-1) > .005:
            why = 'instructions'
        rows.append(dict(row, rejected=why))
    return {'index': index, 'entry': entry, 'page': page, 'rows': rows,
            'steal_ticks' if guest else 'sibling_ticks': ticks}


def observe(exe, index, case, expected, cpu, sibling, disabled):
    cmd = ['taskset', '-c', str(cpu), exe, str(index), str(int(disabled)),
           str(sibling if sibling is not None else -1)]
    output, activity = qualify.window(cpu, sibling, cmd)
    return decode(output, index, case, expected, cpu, activity, guest=sibling is None)


class Context:
    """Keep counts and two timing series, not the raw process records."""
    def __init__(self, context, model, target):
        self.context = context
        self.matches = qualify.matches(model, target)
        self.rejected = Counter()
        self.clean = self.pairs = 0
        self.times = ([], [])

    def add(self, repetition, pair):
        if repetition >= PAIRS or repetition != self.pairs:
            raise ValueError('wrong repetition order')
        if tuple(r['index'] for r in pair) != order(self.context, repetition):
            raise ValueError('wrong process order')
        reasons = {row['rejected'] for r in pair for row in r['rows'] if row['rejected']}
        if not self.matches:
            reasons.add('wrong_target')
        self.rejected.update(sorted(reasons))
        self.clean += not reasons
        self.pairs += 1
        for run in pair:
            chain, probe = run['rows']
            if all(row['rejected'] not in ('clock', 'migration') for row in run['rows']):
                self.times[run['index']%2].append((probe['ns']/TRIPS, chain['ns']/CHAIN))

    def summary(self):
        if self.pairs != PAIRS:
            raise ValueError('incomplete context')
        fallback = []
        for values in self.times:
            if len(values) < 9:
                fallback.append(None)
                continue
            ns, chains = zip(*values)
            ratios = [p/c for p, c in values]
            fallback.append(dict(samples=len(values), probe_ns=median(ns), chain_ns=median(chains),
                                 probe_over_chain=median(ratios), ratio_drift=qualify.drift(ratios),
                                 chain_drift=qualify.drift(chains)))
        return dict(context=self.context, clean_pairs=self.clean, sufficient_pairs=self.clean >= MIN_PAIRS,
                    rejected_pairs=dict(self.rejected), observational_thread_time=fallback)


def collect(root, cpu, disabled=False, *, image='public', clock=None, guard=None):
    env = qualify.environment(cpu)
    if clock is not None:
        qualify.check_c8a(env)
        if (clock['target'] != qualify.C8A or clock['environment'] != env or
                not clock['summary']['qualified'] or clock['forced_fallback'] or disabled):
            raise ValueError('requires matching qualified C8a controls')
        target, sibling = qualify.C8A, None
    else:
        threads = env['topology/thread_siblings_list'].split(',')
        if len(threads) != 2 or str(cpu) not in threads:
            raise ValueError('expected one SMT sibling')
        sibling, = set(map(int, threads)) - {cpu}
        target = qualify.TARGET
    root.mkdir(mode=0o700)
    manifest = probes.build(root, timed=True, image=image)
    cases = manifest['cases']
    expected = [probes.reference(c['kind'], c['spec'], TRIPS) for c in cases]
    manifest.update(target=target, environment=env, sibling=sibling, forced_fallback=disabled,
                    scenario='observational', pairs=PAIRS, minimum_pairs=MIN_PAIRS,
                    schedule='striped-v1', context_rounds=schedule(len(cases)//2),
                    warmup=[CHAIN, 1_000_000], measured=[CHAIN, TRIPS],
                    initial_state=[0x1020304050607081+2*k for k in range(9)],
                    source_register=probes.SOURCE, page_fill=0xa5, page_size=4096,
                    expected=[qualify.trial.digest(data) for data in expected])
    if guard is not None:
        manifest.update(scenario='isolated-smt-idle', reservation=guard())
    if image != 'public':
        manifest.update(page_fill='(i + (i >> 8)) & 255; bytes 128:160 = [15..0] twice',
                        region_size=probes.interactions.SIZE,
                        initial_region=qualify.trial.digest(probes.interactions.initial()))
    path = root/'manifest.json'
    frozen = (json.dumps(manifest, indent=2)+'\n').encode()
    path.write_bytes(frozen)
    exe = root/'probes'
    contexts = [Context(c, env['model name'], target) for c in range(len(cases)//2)]
    digest = sha256()
    with (root/'runs.jsonl').open('xb') as raw:
        for i, row in enumerate(manifest['context_rounds']):
            if guard is not None and guard() != manifest['reservation']:
                raise ValueError('reservation changed')
            for context in row:
                pair = []
                for index in order(context, i):
                    run = observe(exe, index, cases[index], expected[index], cpu, sibling, disabled)
                    pair.append(run)
                    line = (json.dumps(dict(run, context=context, repetition=i))+'\n').encode()
                    raw.write(line)
                    digest.update(line)
                contexts[context].add(i, pair)
            raw.flush()
    if guard is not None and guard() != manifest['reservation']:
        raise ValueError('reservation changed')
    if path.read_bytes() != frozen:
        raise ValueError('manifest changed during collection')
    if qualify.environment(cpu) != env or qualify.trial.digest(exe.read_bytes()) != manifest['hashes']['probes']:
        raise ValueError('environment or timed image changed during collection')
    report = dict(observational_only=True, contexts=[c.summary() for c in contexts],
                  hashes={path.name: qualify.trial.digest(frozen), 'runs.jsonl': digest.hexdigest()})
    (root/'summary.json').write_text(json.dumps(report, indent=2)+'\n')
    return report


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--cpu', type=int, default=3)
    parser.add_argument('--no-perf', action='store_true')
    parser.add_argument('--image', choices=probes.IMAGES, default='public')
    args = parser.parse_args()
    result = collect(args.directory, args.cpu, args.no_perf, image=args.image)
    print('Observational only;', sum(c['sufficient_pairs'] for c in result['contexts']),
          'contexts met the pair minimum;', result['hashes'])
