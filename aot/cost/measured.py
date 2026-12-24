"""Public calibration observations, not a scheduler or a holdout evaluator."""
import argparse
from collections import Counter
from functools import lru_cache
from hashlib import sha256
import json
from math import fsum
from pathlib import Path
from random import Random
from statistics import median

import evidence
import probes
import timed

SEED = 123456789
DRAWS = 10_000


@lru_cache(maxsize=timed.PAIRS-timed.MIN_PAIRS+1)
def central_ranks(n):
    # Resample whole pairs sorted by A/B. For a median only the two middle
    # ranks matter. Use common random draws for contexts of equal sample size.
    if not timed.MIN_PAIRS <= n <= timed.PAIRS:
        raise ValueError('invalid pair count')
    rng = Random(SEED)
    scratch = [0]*n
    counts = Counter()
    for _ in range(DRAWS):
        for i in range(n):
            scratch[i] = rng.randrange(n)
        scratch.sort()
        counts[scratch[(n-1)//2], scratch[n//2]] += 1
    return tuple(counts.items())


def interval(ratios):
    data = sorted(ratios)
    # Weighted order statistics avoid expanding the histogram to 10,000
    # floats per context. Interpolate exactly as inclusive quantiles do.
    bins = sorted(((data[a]+data[b])/2, count) for (a, b), count in central_ranks(len(data)))

    def at(rank):
        for value, count in bins:
            if rank < count:
                return value
            rank -= count
        raise ValueError('incomplete bootstrap')

    def cut(i):
        rank, rem = divmod((DRAWS-1)*i, 40)
        return (at(rank)*(40-rem)+at(rank+1)*rem)/40

    return cut(1), cut(39)


def ordering(low, high):
    if high < .97:
        return 'A'
    if low > 1.03:
        return 'B'
    return 'tie'


def overlap(case):
    if case['kind'] != 'forward':
        return 0
    (store, load, delta), _, _, shift = case['spec']
    return int(-load < delta+shift < store)


def arm(case, values):
    center = median(values)
    row = dict(case, cycles_per_trip=center/timed.TRIPS,
               relative_mad=median(abs(x/center-1) for x in values), overlap=overlap(case))
    if case['kind'] in ('port', 'latency'):
        row['cycles_per_body_op'] = row['cycles_per_trip']/(case['instructions']-2)
    return row


def compare(context, cases, pairs):
    if len(pairs) < timed.MIN_PAIRS or len(pairs) > timed.PAIRS:
        raise ValueError('invalid pair count')
    ratios = [a/b for a, b in pairs]
    ci = interval(ratios)
    arms = [arm(case, values) for case, values in zip(cases, zip(*pairs), strict=True)]
    return dict(context=context, clean_pairs=len(pairs), arms=arms, median_a_over_b=median(ratios),
                ci95=ci, faster=ordering(*ci))


def nnls(points):
    """Two columns, no intercept: check the interior and both boundary rays."""
    xx = sum(x*x for x, y, z in points)
    yy = sum(y*y for x, y, z in points)
    xy = sum(x*y for x, y, z in points)
    xz = fsum(x*z for x, y, z in points)
    yz = fsum(y*z for x, y, z in points)
    det = xx*yy-xy*xy
    if det <= 0:
        raise ValueError('unidentified null A')
    candidates = [(max(0, xz/xx), 0), (0, max(0, yz/yy))]
    a, b = (xz*yy-yz*xy)/det, (yz*xx-xz*xy)/det
    if min(a, b) >= 0:
        candidates.append((a, b))
    return min(candidates, key=lambda c: fsum((c[0]*x+c[1]*y-z)**2 for x, y, z in points))


def baseline(rows):
    arms = [arm for row in rows for arm in row['arms']]
    points = [(a['instructions'], a['overlap'], a['cycles_per_trip']) for a in arms]
    a, b = nnls(points)
    errors = [abs((a*x+b*y)/z-1) for x, y, z in points]
    return dict(instruction=a, overlap=b, training_median_ape=median(errors),
                by_class={kind: median(err for arm, err in zip(arms, errors) if arm['kind'] == kind)
                          for kind in probes.split.AXES})


def build(archive):
    m, samples = evidence.verify(archive)
    if m['image'] != 'public' or len(samples) != 128 or len(m['cases']) != 256:
        raise ValueError('requires the frozen public image')
    rows = [compare(i, m['cases'][2*i:2*i+2], pairs) for i, pairs in enumerate(samples)]
    return dict(schema='ryzen-measured-v1', scope='training-only', evidence=evidence.PINS,
                environment=m['environment'], scenario=m['scenario'], image_hashes=m['hashes'],
                bootstrap=dict(seed=SEED, draws=DRAWS, statistic='median(A/B)',
                               percentile='inclusive', tie_band=[.97, 1.03]),
                contexts=rows, null_a=baseline(rows))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    profile = build(args.archive)
    data = (json.dumps(profile, sort_keys=True, indent=2, allow_nan=False)+'\n').encode()
    with args.output.open('xb') as out:
        out.write(data)
    print('Training only:', sha256(data).hexdigest(), profile['null_a'])
    for kind in probes.split.AXES:
        print(kind, dict(Counter(r['faster'] for r in profile['contexts'] if r['arms'][0]['kind'] == kind)))
