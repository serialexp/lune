"""P0 clock qualification; never fits a profile."""
import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path
import platform
from statistics import median
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / 'blind'))
import paired
import trial

TARGET = 'AMD Ryzen 9 9900X 12-Core Processor'
C8A = 'c8a.large'
SIZES = (1000000, 4000000, 16000000)
FIELDS = 'n chain before after ns enabled running cycles instructions error sibling_ns'.split()
FLAGS = [*trial.FLAGS, '-Wall', '-Wextra', '-Werror', '-no-pie']


def environment(cpu):
    root = Path(f'/sys/devices/system/cpu/cpu{cpu}')
    keys = ('vendor_id', 'cpu family', 'model', 'model name', 'stepping', 'microcode', 'flags')
    for block in Path('/proc/cpuinfo').read_text().strip().split('\n\n'):
        info = dict(tuple(map(str.strip, line.split(':', 1))) for line in block.splitlines() if ':' in line)
        if info['processor'] == str(cpu):
            break
    else:
        raise ValueError('missing CPU')
    files = ['topology/' + f for f in ('physical_package_id', 'core_id', 'thread_siblings_list')]
    files += ['cpufreq/' + f for f in ('scaling_driver', 'scaling_governor', 'scaling_min_freq',
                                      'scaling_max_freq', 'boost', 'energy_performance_preference')]
    boost = root.parent/'cpufreq/boost'
    host = {}
    for key, path in [('instance', '/sys/class/dmi/id/product_name'),
                      ('manufacturer', '/sys/class/dmi/id/sys_vendor'),
                      ('online', '/sys/devices/system/cpu/online'),
                      ('perf_event_paranoid', '/proc/sys/kernel/perf_event_paranoid')]:
        try:
            host[key] = Path(path).read_text().strip()
        except OSError:
            host[key] = None
    return {**host, 'global_boost': boost.read_text().strip() if boost.exists() else None,
            'cpu': cpu, 'kernel': platform.release(), 'machine': platform.machine(),
            **{k: info.get(k) for k in keys},
            **{f: (root/f).read_text().strip() if (root/f).exists() else None for f in files}}


def check_c8a(env):
    if not (env['manufacturer'] == 'Amazon EC2' and env['instance'] == C8A and
            env['machine'] == 'x86_64' and env['vendor_id'] == 'AuthenticAMD' and
            env['cpu family'] == '26' and (env['model name'] or '').startswith('AMD EPYC') and
            env['model'] and env['stepping'] and env['online'] == '0-1' and
            env['cpu'] == 1 and env['topology/thread_siblings_list'] == '1'):
        raise ValueError('expected Amazon EC2 c8a.large, AMD EPYC family 26, CPU 1 without SMT')


def ticks(cpu, sibling):
    if sibling is not None:
        return paired.sibling_ticks(cpu)
    # No sibling on C8a. Retain guest steal ticks, not synthetic idle ticks.
    for line in Path('/proc/stat').read_text().splitlines():
        label, *fields = line.split()
        if label == f'cpu{cpu}' and len(fields) >= 8:
            values = list(map(int, fields[:8]))
            return values[7], sum(values)
    raise ValueError('missing guest CPU accounting')


def window(cpu, sibling, cmd):
    b, t = ticks(cpu, sibling)
    output = subprocess.check_output(cmd, timeout=15)
    busy, total = ticks(cpu, sibling)
    return output, [busy-b, total-t]


def reject(r, cpu):
    if r['before'] != cpu or r['after'] != cpu:
        return 'migration'
    if r['ns'] <= 0:
        return 'clock'
    if r['error']:
        return f"errno:{r['error']}"
    if r['enabled'] != r['running']:
        return 'multiplexed'
    if min(r[k] for k in ('enabled', 'cycles', 'instructions')) <= 0:
        return 'missing'


def screen(r, cpu, ticks, *, guest=False):
    busy, total = ticks
    why = reject(r, cpu)
    if why:
        return why
    if guest:
        if r['sibling_ns'] != -1 or busy != 0 or total <= 0:
            return 'guest_accounting'
        return None
    if not (total > 0 and 0 <= busy <= .05*total and 0 <= r['sibling_ns'] <= .05*r['ns']):
        return 'sibling'


def drift(values):
    return median(values[-4:])/median(values[:4])-1


def matches(model, target):
    return ((target == TARGET and model == TARGET) or
            (target == C8A and (model or '').startswith('AMD EPYC')))


def summarize(runs, cpu, model, *, target=TARGET):
    guest = target == C8A
    reasons = Counter()
    cells, times = defaultdict(list), defaultdict(list)
    for i, run in enumerate(runs):
        order = [(n, c) for n in SIZES for c in (0, 1)]
        if i % 2:
            order.reverse()
        if [(r['n'], r['chain']) for r in run['rows']] != order:
            raise ValueError('incomplete or reordered control batch')
        ns = {}
        for r in run['rows']:
            key = r['n'], r['chain']
            why = screen(r, cpu, run['steal_ticks' if guest else 'sibling_ticks'], guest=guest)
            if why not in ('migration', 'clock'):
                ns[key] = r['ns']/r['n']
            if why:
                reasons[why] += 1
            else:
                cells[key].append(r)
        for n in SIZES:
            if (n, 0) in ns and (n, 1) in ns:
                times[n].append((ns[n, 0]/ns[n, 1], ns[n, 1]))
    failures, summary = [], []
    if not matches(model, target):
        failures.append('wrong_target')
    for c in (0, 1):
        levels = []
        for n in SIZES:
            valid = cells[n, c]
            if len(valid) < 9:
                failures.append(f'insufficient:{n}:{c}')
                continue
            cycles = [r['cycles']/n for r in valid]
            center = median(cycles)
            levels.append(center)
            mad = median(abs(x/center-1) for x in cycles)
            ins = median(r['instructions']/n for r in valid)
            if (mad > .03 or abs(ins/(2+16*c)-1) > .005 or
                    sum(abs(x/center-1) <= .05 for x in cycles) < max(9, .75*len(valid))):
                failures.append(f'unstable:{n}:{c}')
            summary.append(dict(n=n, chain=c, valid=len(valid), cycles=center,
                                relative_mad=mad, instructions=ins))
        if levels and max(levels)/min(levels) > 1.05:
            failures.append(f'scaling:{c}')
    fallback = {}
    for n, values in times.items():
        if len(values) >= 9:
            ratios, chains = zip(*values)
            fallback[n] = dict(empty_over_chain=median(ratios), chain_ns=median(chains),
                               chain_drift=drift(chains), ratio_drift=drift(ratios))
    return dict(qualified=not failures, failures=failures, rejected=dict(reasons),
                per_iteration=summary, observational_thread_time=fallback)


def wait_for_idle(cpu, deadline):
    # Admission only; a quiet lead-in never qualifies the actual sample.
    while time.monotonic() < deadline:
        b, t = paired.sibling_ticks(cpu)
        time.sleep(.25)
        busy, total = paired.sibling_ticks(cpu)
        if total > t and 0 <= busy-b <= .05*(total-t):
            return


def collect(cpu, disabled, attempts=12, wait=0, *, target=TARGET):
    env = environment(cpu)
    if target == C8A:
        check_c8a(env)
        if wait:
            raise ValueError('sibling admission is not applicable to C8a')
        sibling = None
    elif target == TARGET:
        siblings = set(map(int, env['topology/thread_siblings_list'].split(','))) - {cpu}
        sibling = siblings.pop() if len(siblings) == 1 else -1
    else:
        raise ValueError('unknown target')
    runs = []
    with tempfile.TemporaryDirectory() as d:
        exe = Path(d)/'clock'
        subprocess.run([trial.GCC, *FLAGS, HERE/'clock.c', '-o', exe], check=True)
        assembly = subprocess.check_output(['objdump', '-d', '-Mintel', '--disassemble=control', exe], text=True)
        assembly = assembly[assembly.index('<control>:'):]
        deadline = time.monotonic()+wait
        for i in range(attempts):
            if wait:
                wait_for_idle(cpu, deadline)
            cmd = ['taskset', '-c', str(cpu), exe, str(i%2), str(int(disabled)),
                   str(sibling if sibling is not None else -1)]
            output, activity = window(cpu, sibling, cmd)
            runs.append({'steal_ticks' if sibling is None else 'sibling_ticks': activity,
                         'rows': [dict(zip(FIELDS, map(int, line.split()), strict=True))
                                  for line in output.splitlines()]})
        if environment(cpu) != env:
            raise ValueError('environment changed during collection')
        return dict(version=1, target=target, admission_seconds=wait, environment=env, flags=FLAGS, forced_fallback=disabled,
                    gcc=subprocess.check_output([trial.GCC, '-dumpfullversion'], text=True).strip(),
                    source=trial.digest((HERE/'clock.c').read_bytes()),
                    measurement=trial.digest((HERE/'measure.h').read_bytes()), binary=trial.digest(exe.read_bytes()),
                    control=assembly, runs=runs, summary=summarize(runs, cpu, env['model name'], target=target))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('report', type=Path)
    parser.add_argument('--cpu', type=int, default=3)
    parser.add_argument('--no-perf', action='store_true')
    parser.add_argument('--attempts', type=int, choices=(12, 48, 120), default=12)
    parser.add_argument('--wait-idle', type=int, choices=(0, 60, 300, 900), default=0)
    args = parser.parse_args()
    result = collect(args.cpu, args.no_perf, args.attempts, args.wait_idle)
    with args.report.open('x') as f:
        json.dump(result, f, indent=2)
    print(json.dumps(result['summary'], indent=2))
    sys.exit(0 if result['summary']['qualified'] else 1)
