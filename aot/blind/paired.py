"""Compare two manually reviewed entries without recompiling between samples."""
import argparse
import json
from pathlib import Path

import trial


def sibling_ticks(cpu):
    topology = Path(f'/sys/devices/system/cpu/cpu{cpu}/topology/thread_siblings_list')
    siblings = set()
    for group in topology.read_text().strip().split(','):
        ends = group.split('-')
        siblings.update(range(int(ends[0]), int(ends[-1]) + 1))
    labels = {f'cpu{s}' for s in siblings - {cpu}}
    busy = total = 0
    for line in Path('/proc/stat').read_text().splitlines():
        label, *fields = line.split()
        if label in labels:
            ticks = list(map(int, fields[:8]))
            total += sum(ticks)
            busy += sum(ticks) - ticks[3] - ticks[4]
    return busy, total


def compare(old, new, cpu, seed, pairs):
    if not 1 <= pairs <= 50 or not 0 < seed < 2**32:
        raise ValueError('invalid count or seed')
    runs = []
    with trial.compiled(old) as baseline, trial.compiled(new) as revised:
        for i in range(pairs):
            pair = {}
            order = [('old', baseline), ('new', revised)]
            if i % 2:
                order.reverse()
            for key, (exe, _) in order:
                b, t = sibling_ticks(cpu)
                scores = trial.measure(exe, cpu, seed)
                busy, total = sibling_ticks(cpu)
                pair[key] = {'scores': scores, 'sibling_busy': (busy-b)/(total-t) if total > t else None}
            runs.append(pair)
        return {'logical_cpu': cpu, 'seed': seed, 'old': baseline[1], 'new': revised[1], 'pairs': runs}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('baseline', type=Path)
    parser.add_argument('revision', type=Path)
    parser.add_argument('report', type=Path)
    parser.add_argument('--cpu', required=True, type=int)
    parser.add_argument('--seed', required=True, type=int)
    parser.add_argument('--pairs', type=int, default=12)
    args = parser.parse_args()
    result = compare(args.baseline, args.revision, args.cpu, args.seed, args.pairs)
    with args.report.open('x') as output:
        json.dump(result, output, indent=2)
