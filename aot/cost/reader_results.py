"""Paired spacing, readiness and consumer comparisons. No issue-time inference."""
import argparse
from collections import defaultdict
from dataclasses import asdict, replace
from hashlib import sha256
import json
from pathlib import Path
from statistics import median

import composition
import consumers
import crossed
import crossed_results
import depth
import distance
import endpoints
import evidence
import interior
import interventions
import measured
import path_run
import readers
import slot_paths
import spacing
import timed
import vector_depth

SUMMARY = 'e2a6892ebed4346e915578157e96f224c34b2ed2ecfbee5c0a9f9c9bde553646'
PINS = {
    readers: SUMMARY,
    interventions: 'fde27fa50435a62cca10fefd15d31a4c9f3f0bb973ed07d53c799d55e6f784d8',
    crossed: '5ce5683be7ffed91ac1ab1a227dc25ede0dfa6e863d3b5190560a82c1a17178d',
    distance: '13ef7ae602697cab9ae3721018917778607a0fcca3b27ddf4ff89718ecb305bf',
    endpoints: '826e1eb0212069a8ce7e488dc4e7d0282cef1b63e6e2d4c8410b91df3ed3c7bf',
    spacing: '2fc7076415e388c441f1585cb15cfb9b48647c3d89e336b2fdbd6ff26799c4c1',
    interior: '992948d56d60ec83dcd809125c80aafecea825c80aca9fc96795584fd2aa49df',
    slot_paths: '52df685100ef2e827677524f2d52cb18664759d1cfb288e1076365b3ed6407d9',
    composition: 'ccc33058f01aec12e53d0aa312f22fa1f90eb0d5808bb3b5bae713fa1b9a8152',
    vector_depth: '5644a39bc80d88b8649f79bfe0d675b1fefac9be4abdbaea6f8c3c1b7870e693',
    consumers: 'd0a5afffe68ad236706cbbceabe9a5d1253c52d46ee89a6857d3fed47ad78bc8',
    depth: 'be6c8e8c1676717180932e370ad17e874c0149130de460d9dc35a4c55d5f9227',
}


def replay(root, image=readers):
    return replay_image(root, image, PINS[image])


def replay_image(root, image, pin, environment=None):
    summary = json.loads(evidence.checked(root/'summary.json', pin))
    m = json.loads(evidence.checked(root/'manifest.json', summary['manifest']))
    clock = json.loads(evidence.checked(root/'clock.json', m['hashes']['clock.json']))
    evidence.controls(clock)
    evidence.check_reservation(m.get('reservation'))
    if environment is not None and environment != m['environment']:
        raise ValueError('incompatible prediction host')
    entries = list(image.cases())
    expected = [sha256(image.reference(c, timed.TRIPS)).hexdigest() for c in entries]
    if (m['image'] != image.NAME or m['scenario'] != 'isolated-smt-idle' or
            m['environment'] != clock['environment'] or m['context_rounds'] != timed.schedule(len(entries)//2) or
            m['expected'] != expected or path_run.hashes(root, image) != m['hashes'] or
            image.inspect((root/'linked.txt').read_text(), entries) != m['cases']):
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


def report(samples, image=readers):
    groups = defaultdict(list)
    for i, ((contrast, a, b), pairs) in enumerate(zip(image.pairs(), samples, strict=True)):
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
    result = dict(schema=image.NAME, summary=PINS[image], seed=measured.SEED, draws=measured.DRAWS,
                  units='core cycles per probe trip', rows=rows)
    if image in (crossed, interventions):
        result['counterbalanced'] = crossed_results.summarize(rows)
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('output', type=Path)
    choice = parser.add_mutually_exclusive_group()
    choice.add_argument('--consumers', action='store_const', const=consumers, dest='image')
    choice.add_argument('--interior', action='store_const', const=interior, dest='image')
    choice.add_argument('--crossed', action='store_const', const=crossed, dest='image')
    choice.add_argument('--interventions', action='store_const', const=interventions, dest='image')
    choice.add_argument('--distance', action='store_const', const=distance, dest='image')
    choice.add_argument('--endpoints', action='store_const', const=endpoints, dest='image')
    choice.add_argument('--spacing', action='store_const', const=spacing, dest='image')
    choice.add_argument('--slots', action='store_const', const=slot_paths, dest='image')
    choice.add_argument('--depth', action='store_const', const=depth, dest='image')
    args = parser.parse_args()
    image = args.image or readers
    result = report(replay(args.root, image), image)
    with args.output.open('x') as f:
        json.dump(result, f, sort_keys=True, indent=2, allow_nan=False)
        f.write('\n')
    for row in result['rows']:
        a = row['first']
        shape = []
        if image is readers:
            shape = [a['width'], a['work'], 'late' if a['late'] else 'adjacent', a['delay']]
        elif image is depth:
            shape = [a['depth'], 'branch' if a['branch'] else 'nop']
        if image in (crossed, interventions):
            shape = [a['mode'], a['slots'][2:4], row['second']['slots'][2:4]]
        elif image in (slot_paths, interior, spacing, endpoints, distance):
            shape = [a['chain'], 'JE' if a['branch'] else 'NOP']
            if image in (interior, spacing, endpoints, distance):
                shape.extend((a['slots'], row['second']['slots']))
        else:
            shape.append('linked' if a['overlap'] else 'disjoint')
        print(row['contrast'], *shape, f"{row['a']:.3f} / {row['b']:.3f}",
              ' '.join(p['faster'] for p in row['placements']))
