"""Replay the pinned isolated Ryzen archive offline. Never execute archived binaries."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re

import probes
import qualify
import timed

# These three independently recorded roots commit transitively to manifests,
# linked images, sources and process streams. Never learn pins from the input.
PINS = {
    'clock.json': '8f78f57db5ea253cc489ebaa77b2ba1aa3a6a620073b4d5f38d43fe647eca858',
    'reservation.json': '00ff6b42fe12a049e0c7b95e742fa18fb2b10666f97fff80cdf4e1a9fb1b29cd',
    'summary.json': '6a5ef5c5dda198d5f95cee2728dee6e631fc6890805cb9982003b35e4cff338a',
}
SIZES = {'public': 128, 'interactions': 128, 'operands': 32}
CPU = 3


def checked(path, digest):
    with path.open('rb') as f:
        data = f.read(4*1024*1024+1)
    if len(data) > 4*1024*1024 or sha256(data).hexdigest() != digest:
        raise ValueError(f'wrong size or digest: {path.name}')
    return data


def check_reservation(record):
    # Validate archived facts, never the replay machine's current topology.
    expected = dict(unit='mahina-cost.service', affinity=[CPU], partition={
        'cpuset.cpus.partition': 'isolated',
        'cpuset.cpus.effective': '3,15',
        'cpuset.cpus.exclusive.effective': '3,15',
    }, other_cpus=dict.fromkeys(('user.slice', 'system.slice', 'init.scope'), '0-2,4-14,16-23'))
    if record != expected:
        raise ValueError('wrong Ryzen reservation')


def controls(clock):
    env = clock['environment']
    if (env['cpu'] != CPU or env['topology/thread_siblings_list'] != '3,15' or
            clock['target'] != qualify.TARGET or clock['forced_fallback'] or len(clock['runs']) != 48):
        raise ValueError('wrong clock target or batch')
    result = qualify.summarize(clock['runs'], CPU, env['model name'])
    if not result['qualified'] or json.loads(json.dumps(result)) != clock['summary']:
        raise ValueError('unqualified or inconsistent clock')
    checked(qualify.HERE/'clock.c', clock['source'])
    checked(qualify.HERE/'measure.h', clock['measurement'])


def image(root, name, pins, clock, reservation):
    m = json.loads(checked(root/'manifest.json', pins['manifest.json']))
    if (m['image'] != name or not m['timed'] or m['diagnostic'] != (name != 'public') or
            m['environment'] != clock['environment'] or m['target'] != qualify.TARGET or
            m['scenario'] != 'isolated-smt-idle' or m['reservation'] != reservation or
            m['sibling'] != 15 or m['forced_fallback'] or m['pairs'] != timed.PAIRS or
            m['minimum_pairs'] != timed.MIN_PAIRS or m['measured'] != [timed.CHAIN, timed.TRIPS] or
            m['context_rounds'] != timed.schedule(SIZES[name]) or m['schedule'] != 'striped-v1' or
            m['hashes']['measure.h'] != clock['measurement']):
        raise ValueError(f'{name}: wrong scenario, harness or schedule')
    for item, digest in m['hashes'].items():
        if item in ('probes', 'probes.S', 'linked.txt'):
            path = root/item
        elif item == 'paired.py':
            path = qualify.trial.HERE/item
        else:
            path = qualify.HERE/item
        data = checked(path, digest)
        if item == 'linked.txt':
            text = data.decode()
    entries = list(probes.IMAGES[name]())
    rows = probes.inspect(text, entries)
    addresses = {int(i): int(pc, 16) for pc, i in re.findall(r'^([0-9a-f]+) <probe(\d+)>:', text, re.M)}
    for i, row in enumerate(rows):
        row['entry'] = addresses[i]
    if len(rows) != 2*SIZES[name] or json.loads(json.dumps(rows)) != m['cases']:
        raise ValueError(f'{name}: linked cases differ')
    outputs = [sha256(probes.reference(*entry, timed.TRIPS)).hexdigest() for entry in entries]
    if m['expected'] != outputs:
        raise ValueError(f'{name}: output reference changed')
    return m


def validate(run, context, repetition, index, case):
    if ((run['context'], run['repetition'], run['index'], run['entry']) !=
            (context, repetition, index, case['entry']) or run['page'] <= 0 or run['page']%4096):
        raise ValueError('wrong process identity or order')
    for row, (n, chain, count) in zip(run['rows'], ((timed.CHAIN, 1, 18),
                                                   (timed.TRIPS, 0, case['instructions'])), strict=True):
        if (row['n'], row['chain']) != (n, chain):
            raise ValueError('wrong measurement boundary')
        reason = qualify.screen(row, CPU, run['sibling_ticks'])
        if not reason and abs(row['instructions']/(n*count)-1) > .005:
            reason = 'instructions'
        if row['rejected'] != reason:
            raise ValueError('screen mismatch')


def replay(stream, m, digest):
    # A round interleaves all contexts. Keep only paired counters from the
    # public training images; diagnostics never supply calibration samples.
    stats = [timed.Context(i, m['environment']['model name'], qualify.TARGET)
             for i in range(len(m['cases'])//2)]
    public = ('public', 'mixed-v1', 'readers-v1', 'consumers-v1', 'depth-v1',
              'vector-depth-v1', 'composition-v1', 'slot-paths-v1', 'interior-v1', 'spacing-v1',
              'endpoints-v1', 'distance-v1', 'crossed-v1', 'interventions-v1', 'roundtrip-v1')
    samples = [[] for _ in stats] if m['image'] in public else None
    raw = sha256()
    for i, row in enumerate(m['context_rounds']):
        for c in row:
            pair = []
            for index in timed.order(c, i):
                line = stream.readline(4096)
                if not line.endswith(b'\n'):
                    raise ValueError('truncated or oversized process record')
                raw.update(line)
                run = json.loads(line)
                validate(run, c, i, index, m['cases'][index])
                pair.append(run)
            stats[c].add(i, pair)
            if samples is not None and not any(r['rejected'] for arm in pair for r in arm['rows']):
                if i%2:
                    pair.reverse()
                samples[c].append(tuple(arm['rows'][1]['cycles'] for arm in pair))
    if stream.read(1) or raw.hexdigest() != digest:
        raise ValueError('extra data or wrong process digest')
    summaries = [s.summary() for s in stats]
    if not all(s['sufficient_pairs'] for s in summaries):
        raise ValueError('insufficient clean pairs')
    return summaries, samples


def verify(root):
    clock, reservation, summary = [json.loads(checked(root/name, digest)) for name, digest in PINS.items()]
    controls(clock)
    check_reservation(reservation)
    for name, count in SIZES.items():
        path = root/name
        pins = summary[name]['hashes']
        m = image(path, name, pins, clock, reservation)
        with (path/'runs.jsonl').open('rb') as stream:
            rows, samples = replay(stream, m, pins['runs.jsonl'])
        with (path/'summary.json').open('rb') as stream:
            report = json.loads(stream.read(512*1024))
            if stream.read(1):
                raise ValueError('oversized summary')
        if (report != dict(observational_only=True, contexts=rows, hashes=pins) or
                summary[name] != dict(required=count, sufficient=count, hashes=pins,
                                      clean_pairs=sum(r['clean_pairs'] for r in rows))):
            raise ValueError(f'{name}: inconsistent summary')
        if name == 'public':
            training = m, samples
    return training


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    manifest, samples = verify(parser.parse_args().archive)
    print('Verified isolated Ryzen v1:', len(samples), 'training contexts,', sum(map(len, samples)), 'clean pairs')
