"""Manual pt-amd job: qualify first, never export fitted cycle costs."""
import argparse
import json
import os
from pathlib import Path

import qualify
import timed

CPU = 1
ATTEMPTS = 48


def write(path, data):
    with path.open('x') as f:
        json.dump(data, f, indent=2)
        f.write('\n')


def profile(suite, clock, reports):
    summary = clock['summary']
    counts = {'clock.qualified': int(summary['qualified']),
              'clock.cells': sum(len(run['rows']) for run in clock['runs']),
              'clock.rejected': sum(summary['rejected'].values()),
              'clock.counter_errors': sum(row['error'] != 0 for run in clock['runs'] for row in run['rows'])}
    required = {'clock.qualified': 1, 'clock.cells': 6*ATTEMPTS}
    if suite == 'full':
        for name, size in [('public', 128), ('interactions', 128)]:
            contexts = reports[name]['contexts'] if name in reports else []
            counts[f'{name}.contexts'] = len(contexts)
            counts[f'{name}.sufficient'] = sum(c['sufficient_pairs'] for c in contexts)
            counts[f'{name}.clean_pairs'] = sum(c['clean_pairs'] for c in contexts)
            required[f'{name}.sufficient'] = size
    return dict(schema_version=1, profile='native-cost-amd',
                workload=dict(name='native-cost-controls', parameters=dict(
                    suite=suite, instance=qualify.C8A, cpu=CPU, attempts=ATTEMPTS)),
                contract=dict(rules=[dict(measurement=k, comparison='gte', value=v, unit='count')
                                     for k, v in required.items()]),
                measurements=[dict(name=k, value=v, unit='count') for k, v in counts.items()])


def run(root, suite):
    if suite not in ('clock', 'full'):
        raise ValueError('unknown suite')
    root.mkdir(mode=0o700)
    env = qualify.environment(CPU)
    write(root/'environment.json', env)
    qualify.check_c8a(env)
    # Keep the Python parent and compiler on CPU 0. taskset pins each fresh
    # measurement child to CPU 1; the runner and kernel are not reconfigured.
    original = os.sched_getaffinity(0)
    if original != {0, 1}:
        raise ValueError('both C8a cores must be available')
    reports = {}
    try:
        os.sched_setaffinity(0, {0})
        clock = qualify.collect(CPU, False, ATTEMPTS, target=qualify.C8A)
        write(root/'clock.json', clock)
        print(json.dumps(clock['summary'], indent=2), flush=True)
        if clock['environment'] != env:
            raise ValueError('runner changed before controls')
        if suite == 'full' and clock['summary']['qualified']:
            for name in ('public', 'interactions'):
                reports[name] = timed.collect(root/name, CPU, diagnostic=name == 'interactions', clock=clock)
    finally:
        os.sched_setaffinity(0, original)
    # Report failed admission as a failed Gothab contract, not a missing upload.
    write(root/'profile.json', profile(suite, clock, reports))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--suite', choices=('clock', 'full'), default='clock')
    args = parser.parse_args()
    run(args.directory, args.suite)
