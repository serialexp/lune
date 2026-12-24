"""Bind measured path proxies to pinned success graphs, not whole-loop predictions."""
import argparse
from collections import defaultdict
from hashlib import sha256
import json
from pathlib import Path
import re
from statistics import median
import struct

import calibrate
import evidence
import measured
import mixed_probes as mp
import mixed_run
import timed

SUMMARY = '286914a84d12262155155fb78910709398fe5902981b2d6adac36037132442e3'
GRAPHS = '00e556dd57045f29678dcf6c9231b79cd6cd1b16b6de8307298440b3bfafe5fb'
CONSTRAINTS = '6c93332f3a668152e5413101e6f4401ffac7e1336b02ad35735f145aac525a74'


def replay(root):
    summary = json.loads(evidence.checked(root/'summary.json', SUMMARY))
    m = json.loads(evidence.checked(root/'manifest.json', summary['manifest']))
    clock = json.loads(evidence.checked(root/'clock.json', m['hashes']['clock.json']))
    evidence.controls(clock)
    evidence.check_reservation(m.get('reservation'))
    entries = list(mp.cases())
    expected = [sha256(mp.reference(c, timed.TRIPS)).hexdigest() for c in entries]
    if (m['image'] != 'mixed-v1' or m['scenario'] != 'isolated-smt-idle' or
            m['environment'] != clock['environment'] or m['context_rounds'] != timed.schedule(32) or
            m['expected'] != expected or mixed_run.hashes(root) != m['hashes'] or
            mp.inspect((root/'linked.txt').read_text(), entries) != m['cases']):
        raise ValueError('mixed manifest drift')
    with (root/'runs.jsonl').open('rb') as stream:
        stats, samples = evidence.replay(stream, m, summary['runs'])
    if stats != summary['contexts']:
        raise ValueError('mixed summary drift')
    return m, samples


def observations(samples):
    groups = defaultdict(list)
    for (kind, offset, width, linked), pairs in zip(list(mp.cases())[::2], samples, strict=True):
        if not linked or not timed.MIN_PAIRS <= len(pairs) <= timed.PAIRS:
            raise ValueError('invalid paired sample')
        a, b = zip(*pairs)
        ratios = [x/y for x, y in pairs]
        key = kind if not width else f'byte-{width}'
        groups[key].append(dict(offset=offset, pairs=len(pairs), linked=median(a)/timed.TRIPS,
                                control=median(b)/timed.TRIPS, ratio=median(ratios),
                                ci95=measured.interval(ratios)))
    return {key: dict(placements=rows, **{arm: calibrate.spread([r[arm] for r in rows])
                                        for arm in ('linked', 'control')}) for key, rows in groups.items()}


def recurrence(g):
    """Intersect forward and backward reachability around the carried store."""
    ops = g['operations']
    carry, = [e for e in g['edges'] if e['space'] == 'checksum']
    start, stop = carry['consumer'], carry['producer']
    if (carry['distance'], carry['start'], carry['size']) != (1, 0, 8) or not start < stop:
        raise ValueError('bad checksum recurrence')
    parents, children = defaultdict(set), defaultdict(set)
    for e in g['edges']:
        if not e['distance']:
            u, v = e['producer'], e['consumer']
            if u >= v:
                raise ValueError('non-forward dependency')
            parents[v].add(u)
            children[u].add(v)
    forward, backward = {start}, {stop}
    for i in range(start, stop):
        if i in forward:
            forward.update(children[i])
    for i in range(stop, start, -1):
        if i in backward:
            backward.update(parents[i])
    ids = sorted(forward & backward)
    if not ids or ops[stop]['text'] != 'mov QWORD PTR [r8],rdx':
        raise ValueError('broken checksum path')
    for kind, chain in mp.CHAINS.items():
        first = stop-len(chain)
        if first < 0:
            continue
        actual = []
        for op in ops[first:stop]:
            text = op['text']
            for part in op['reads']:
                if part['space'] == 'constants':
                    symbol = {0x488820: 'magic', 0x488828: 'modulus'}[part['start']]
                    text = re.sub(r'rip\+0x[0-9a-f]+', 'rip+'+symbol, text)
            actual.append(text)
        if tuple(actual) == chain:
            # Independent zero-high and pre-reduction are in the measured
            # context, not on the checksum's loop-carried dependency path.
            wanted = [i for i in range(first, stop+1) if i >= start and ops[i]['text'] != 'xor edx,edx']
            if ids == wanted and start == first + next(i for i, t in enumerate(chain) if t.startswith('add ')):
                return kind, ids
    raise ValueError('unmeasured reduction')


def bind(g, groups):
    kind, ids = recurrence(g)
    ops = g['operations']
    reads = []
    for e in g['edges']:
        if e['space'] != 'wire':
            continue
        u, v = e['producer'], e['consumer']
        part = ops[v]['reads'][e['input']]
        width = part['size']
        if (e['distance'] or e['start'] != 2 or e['size'] != 1 or part['start'] != 2 or
                ops[u]['text'] != 'mov BYTE PTR [rdi+0x2],cl' or
                ops[v]['text'] != f'{mp.WIDTHS[width]} PTR [rdi+0x2]'):
            raise ValueError('unmatched byte dependency')
        reads.append(dict(store=u, load=v, gap=v-u-1, observation=f'byte-{width}'))
    if reads and (len(reads) != 2 or reads[0]['gap'] != 0 or reads[1]['observation'] != 'byte-4'):
        raise ValueError('unexpected wire path')
    return dict(reduction=kind, carried_operations=ids, wire_reads=reads,
                reduction_proxy_cycles=groups[kind]['linked'],
                adjacent_proxy_cycles=groups[reads[0]['observation']]['linked'] if reads else None,
                full_cycles=None, unsupported=['delivery', 'mixed resources', 'finite window'] +
                (['separated overlapping reads and replay'] if reads else []))


def build(root):
    m, samples = replay(root/'isolated-mixed-v1')
    profile = json.loads(evidence.checked(root/'ryzen-constraints-v1.json', CONSTRAINTS))
    if profile['environment'] != m['environment'] or profile['scenario'] != m['scenario']:
        raise ValueError('incompatible Ryzen profiles')
    graphs = json.loads(evidence.checked(root/'smallarray-graphs-v1.json', GRAPHS))
    groups = observations(samples)
    traces = {}
    for name, g in graphs['traces'].items():
        binary = evidence.checked(root/'p0-v1'/name/'judge.elf', g['binary'])
        # The pinned non-PIE images map .rodata at file offset VA-0x400000.
        if struct.unpack_from('<QQ', binary, 0x88820) != (mp.MAGIC, mp.MOD):
            raise ValueError('wrong reduction constants')
        traces[name] = bind(g, groups)
    return dict(schema='mixed-paths-v1', scope='isolated subloop proxies only', summary=SUMMARY,
                constraints=CONSTRAINTS, graphs=GRAPHS, scenario=m['scenario'], observations=groups,
                traces=traces, seed=measured.SEED, draws=measured.DRAWS)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    result = build(args.root)
    with args.output.open('x') as f:
        json.dump(result, f, sort_keys=True, indent=2, allow_nan=False)
        f.write('\n')
    for key, obs in result['observations'].items():
        print(key, obs['linked']['center'], obs['control']['center'])
