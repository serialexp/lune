"""Conditional homogeneous-loop costs from the frozen public Ryzen profile."""
import argparse
from collections import defaultdict
from hashlib import sha256
import json
from pathlib import Path
from statistics import median

import evidence

PROFILE = '33ed622ee4bad3a507940fbee1773e0520cb5e0d2f42fb23af6a1bdfb9e19fdd'
# Only the destructive destination is varied along a dependency chain.
FORMS = {
    'add': 'REX.W 01 /r dst64,rcx',
    'xor': 'REX.W 31 /r dst64,rcx',
    'imul': 'REX.W 0F AF /r dst64,rcx',
    'bswap': 'REX.W 0F C8+rd dst64',
    'ror': 'REX.W C1 /1 dst64,7',
}


def spread(values):
    return dict(low=min(values), center=median(values), high=max(values))


def shape(row):
    op, count, _, variant = row['spec']
    if not isinstance(op, str) or op not in FORMS:
        raise ValueError('unknown form')
    if row['kind'] == 'port':
        lanes, length = count, count*variant
    elif row['kind'] == 'latency':
        lanes, length = variant, count
    elif row['kind'] == 'front':
        lanes, length = 8, count
    else:
        raise ValueError('not a homogeneous loop')
    if not 1 <= lanes <= 8 or length < lanes or length%lanes or row['instructions'] != length+2:
        raise ValueError('invalid loop shape')
    return op, length, length//lanes


def fit_registers(contexts):
    # Infer the per-edge interval from one-chain recurrences. The independent
    # two-chain arm is reserved for a transfer check, not another lag sample.
    chains, streams = defaultdict(list), defaultdict(list)
    for ctx in contexts:
        a, b = ctx['arms']
        if a['kind'] not in ('latency', 'port'):
            continue
        op, _, depth = shape(a)
        if a['kind'] == 'latency':
            chains[op].append((ctx['context'], a['cycles_per_trip']/depth))
        elif a['spec'][1] == 8:
            _, length, _ = shape(b)
            streams[op].append((ctx['context'], b['cycles_per_trip']/length))

    result = {}
    for op, encoding in FORMS.items():
        lag = spread([v for _, v in chains[op]]) if chains[op] else None
        demand = spread([v for _, v in streams[op]]) if streams[op] else None
        # At eight lanes, a serialized chain alone may explain the entire
        # interval. In that case no point estimate for a resource is justified.
        if demand is None:
            status = 'unmeasured'
        elif lag is None:
            status = 'stream-only'
        elif demand['low']*8 <= 1.03*lag['high']:
            status = 'recurrence-compatible'
        else:
            status = 'effective-loop-demand'
        result[op] = dict(encoding=encoding, dst_to_dst_cycles=lag,
                          chain_contexts=[i for i, _ in chains[op]],
                          eight_lane_cycles_per_op=demand, resource_status=status,
                          stream_contexts=[i for i, _ in streams[op]],
                          port_reservations=None, source_to_dst_cycles=None, flags_lag=None)
    return result


def estimate(form, length, depth):
    """Combine concurrent constraints, not additive instruction prices."""
    if depth <= 0 or length%depth or not 1 <= length//depth <= 8:
        raise ValueError('invalid recurrence depth')
    lag = form['dst_to_dst_cycles']
    demand = form['eight_lane_cycles_per_op']
    if lag is None:
        return None
    if demand is None:
        # Only one- and two-chain families were exercised without a stream.
        if length//depth > 2:
            return None
        return {key: depth*v for key, v in lag.items()}
    if form['resource_status'] == 'recurrence-compatible':
        # The unknown resource term ranges from nonbinding to the observed
        # stream envelope. Do not attribute its median to execution ports.
        return dict(low=depth*lag['low'], center=depth*lag['center'],
                    high=max(depth*lag['high'], length*demand['high']))
    return {key: max(depth*lag[key], length*demand[key]) for key in lag}


def geometry(store, load, delta):
    if store <= 0 or load <= 0:
        raise ValueError('invalid access width')
    if delta >= store or delta+load <= 0:
        return 'disjoint'
    if delta == 0 and store == load:
        return 'exact'
    if 0 <= delta and delta+load <= store:
        return 'contained-start' if delta == 0 else 'contained-offset'
    return 'partial'


def forwarding(contexts):
    # The gap is program order, not an issue-time bin. Keep both placements
    # and the paired control: never turn a matched ratio into a load lag.
    groups = defaultdict(list)
    for row in contexts:
        a, b = row['arms']
        if a['kind'] != 'forward':
            continue
        (store, load, delta), gap, offset, shift = a['spec']
        if (shift != 0 or b['kind'] != 'forward' or a['spec'][:-1] != b['spec'][:-1] or
                b['spec'][-1] != 128 or geometry(store, load, delta) == 'disjoint' or
                geometry(store, load, delta+128) != 'disjoint'):
            raise ValueError('unmatched forwarding control')
        groups[store, load, delta, gap].append(dict(
            context=row['context'], store_offset_mod64=offset, overlap_cycles=a['cycles_per_trip'],
            disjoint_cycles=b['cycles_per_trip'], ratio=row['median_a_over_b'], ci95=row['ci95']))
    return [dict(store_bytes=s, load_bytes=l, delta=d, geometry=geometry(s, l, d), gap_adds=g,
                 cycles_per_trip=spread([r['overlap_cycles'] for r in group]), placements=group,
                 issue_separation=None, replay=None, lag=None)
            for (s, l, d, g), group in sorted(groups.items())]


def errors(rows):
    if not rows:
        return None
    return dict(arms=len(rows), median_ape=median(r['ape'] for r in rows),
                max_ape=max(r['ape'] for r in rows),
                null_a_median_ape=median(r['null_a_ape'] for r in rows))


def audit(profile, forms):
    # In-sample stress check. Compare null A on precisely the same arms.
    baseline = profile['null_a']
    rows = []
    totals = defaultdict(int)
    by_class = defaultdict(list)
    for ctx in profile['contexts']:
        for side, arm in zip('AB', ctx['arms'], strict=True):
            totals[arm['kind']] += 1
            if arm['kind'] == 'forward':
                continue
            op, length, depth = shape(arm)
            form = forms[op]
            cost = estimate(form, length, depth)
            if cost is None:
                continue
            actual = arm['cycles_per_trip']
            null = baseline['instruction']*arm['instructions']
            used = ctx['context'] in form['chain_contexts' if side == 'A' else 'stream_contexts']
            rows.append(dict(context=ctx['context'], side=side, kind=arm['kind'], op=op,
                             used_to_fit=used, loop_offset=arm['address']%64,
                             interval=cost, observed=actual, residual=actual-cost['center'],
                             ape=abs(cost['center']/actual-1), null_a_ape=abs(null/actual-1)))
            by_class[arm['kind']].append(rows[-1])
    return dict(total_arms=2*len(profile['contexts']), modeled=errors(rows),
                not_fit_inputs=errors([r for r in rows if not r['used_to_fit']]),
                by_class={k: dict(total=n, modeled=errors(by_class[k])) for k, n in totals.items()},
                rows=rows)


def build(path):
    profile = json.loads(evidence.checked(path, PROFILE))
    if (profile['scope'] != 'training-only' or profile['scenario'] != 'isolated-smt-idle' or
            profile['evidence'] != evidence.PINS or profile['schema'] != 'ryzen-measured-v1'):
        raise ValueError('wrong measured profile')
    forms = fit_registers(profile['contexts'])
    return dict(schema='ryzen-constraints-v1', scope='homogeneous-training-only', measured_sha256=PROFILE,
                environment=profile['environment'], scenario=profile['scenario'], forms=forms,
                forwarding_observations=forwarding(profile['contexts']), training=audit(profile, forms))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('profile', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    result = build(args.profile)
    data = (json.dumps(result, sort_keys=True, indent=2, allow_nan=False)+'\n').encode()
    with args.output.open('xb') as out:
        out.write(data)
    print('Training only:', sha256(data).hexdigest())
    for op, form in result['forms'].items():
        print(op, form['dst_to_dst_cycles'], form['resource_status'], form['eight_lane_cycles_per_op'])
    print({k: v for k, v in result['training'].items() if k != 'rows'})
