"""Paired comparisons for adjacent versus separated reads. No issue-time inference."""
import argparse
from collections import defaultdict
from dataclasses import asdict, replace
from hashlib import sha256
import json
from pathlib import Path
from statistics import median

import evidence
import measured
import path_run
import readers
import timed

SUMMARY = 'e2a6892ebed4346e915578157e96f224c34b2ed2ecfbee5c0a9f9c9bde553646'


def replay(root):
    summary = json.loads(evidence.checked(root/'summary.json', SUMMARY))
    m = json.loads(evidence.checked(root/'manifest.json', summary['manifest']))
    clock = json.loads(evidence.checked(root/'clock.json', m['hashes']['clock.json']))
    evidence.controls(clock)
    entries = list(readers.cases())
    expected = [sha256(readers.reference(c, timed.TRIPS)).hexdigest() for c in entries]
    if (m['image'] != readers.NAME or m['scenario'] != 'isolated-smt-idle' or
            m['environment'] != clock['environment'] or m['context_rounds'] != timed.schedule(len(entries)//2) or
            m['expected'] != expected or path_run.hashes(root, readers) != m['hashes'] or
            readers.inspect((root/'linked.txt').read_text(), entries) != m['cases']):
        raise ValueError('reader manifest drift')
    with (root/'runs.jsonl').open('rb') as stream:
        stats, samples = evidence.replay(stream, m, summary['runs'])
    if stats != summary['contexts']:
        raise ValueError('reader summary drift')
    return samples


def compare(pairs):
    if not timed.MIN_PAIRS <= len(pairs) <= timed.PAIRS or any(min(x, y) <= 0 for x, y in pairs):
        raise ValueError('invalid paired measurements')
    a, b = zip(*pairs)
    ratios = [x/y for x, y in pairs]
    interval = measured.interval(ratios)
    return dict(pairs=len(pairs), a=median(a)/timed.TRIPS, b=median(b)/timed.TRIPS,
                ratio=median(ratios), ci95=interval, faster=measured.ordering(*interval))


def report(samples):
    groups = defaultdict(list)
    for i, ((contrast, a, b), pairs) in enumerate(zip(readers.pairs(), samples, strict=True)):
        key = contrast, replace(a, offset=0), replace(b, offset=0)
        groups[key].append(dict(context=i, offset=a.offset, **compare(pairs)))
    rows = []
    for key, placements in groups.items():
        if [p['offset'] for p in placements] != [0, 16, 32, 48]:
            raise ValueError('incomplete placements')
        contrast, a, b = key
        first, second = asdict(a), asdict(b)
        del first['offset'], second['offset']
        rows.append(dict(contrast=contrast, first=first, second=second, placements=placements,
                         a=median(p['a'] for p in placements), b=median(p['b'] for p in placements)))
    return dict(schema=readers.NAME, summary=SUMMARY, seed=measured.SEED, draws=measured.DRAWS,
                units='core cycles per probe trip', rows=rows)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    result = report(replay(args.root))
    with args.output.open('x') as f:
        json.dump(result, f, sort_keys=True, indent=2, allow_nan=False)
        f.write('\n')
    for row in result['rows']:
        a = row['first']
        print(row['contrast'], a['width'], a['work'], 'linked' if a['overlap'] else 'disjoint',
              'late' if a['late'] else 'adjacent', a['delay'], f"{row['a']:.3f} / {row['b']:.3f}",
              ' '.join(p['faster'] for p in row['placements']))
