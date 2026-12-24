"""Opt-in Ryzen reservation. Only systemd's fixed tee pre-start runs as root."""
import argparse
import os
from pathlib import Path
import subprocess

import qualify
import runner
import timed

CPU = 3
PAIR = '3,15'
UNIT = 'mahina-cost.service'
CG = Path('/sys/fs/cgroup')
GROUP = CG/UNIT
PHYSICAL = Path('/sys/devices/system/cpu')


def check_host():
    if os.geteuid() == 0:
        raise ValueError('run as the unprivileged benchmark owner')
    if (PHYSICAL/'online').read_text().strip() != '0-23' or any(
            (PHYSICAL/f'cpu{cpu}/topology/thread_siblings_list').read_text().strip() != PAIR
            for cpu in (3, 15)):
        raise ValueError('expected 24 threads with siblings 3,15')
    if not qualify.matches(qualify.environment(CPU)['model name'], qualify.TARGET):
        raise ValueError('wrong Ryzen target')


def masks():
    return {name: (CG/name/'cpuset.cpus.effective').read_text().strip()
            for name in ('user.slice', 'system.slice', 'init.scope')}


def check_free():
    if (GROUP.exists() or (CG/'cpuset.cpus.isolated').read_text().strip() or
            set(masks().values()) != {'0-23'}):
        raise ValueError('expected unreserved CPUs and no existing cost service')


def verify():
    if Path('/proc/self/cgroup').read_text().strip() != f'0::/{UNIT}' or os.sched_getaffinity(0) != {CPU}:
        raise ValueError('expected the dedicated service pinned to CPU 3')
    state = {key: (GROUP/key).read_text().strip() for key in
             ('cpuset.cpus.partition', 'cpuset.cpus.effective', 'cpuset.cpus.exclusive.effective')}
    others = masks()
    if (state['cpuset.cpus.partition'] != 'isolated' or state['cpuset.cpus.effective'] != PAIR or
            state['cpuset.cpus.exclusive.effective'] != PAIR or
            (CG/'cpuset.cpus.isolated').read_text().strip() != PAIR or
            set(others.values()) != {'0-2,4-14,16-23'}):
        raise ValueError(f'core is not isolated: {state}, {others}')
    return dict(unit=UNIT, affinity=[CPU], partition=state, other_cpus=others)


def measure(root):
    check_host()
    reservation = verify()
    root.mkdir(mode=0o700)
    runner.write(root/'reservation.json', reservation)
    clock = qualify.collect(CPU, False, runner.ATTEMPTS)
    runner.write(root/'clock.json', clock)
    verify()
    if clock['target'] != qualify.TARGET or clock['forced_fallback'] or not clock['summary']['qualified']:
        raise ValueError('Ryzen clock did not qualify')
    summary = {}
    for image, needed in runner.CONTEXTS.items():
        if qualify.environment(CPU) != clock['environment']:
            raise ValueError('clock environment changed')
        report = timed.collect(root/image, CPU, image=image, guard=verify)
        rows = report['contexts']
        if len(rows) != needed:
            raise ValueError('incomplete image')
        summary[image] = dict(required=needed, sufficient=sum(r['sufficient_pairs'] for r in rows),
                              clean_pairs=sum(r['clean_pairs'] for r in rows), hashes=report['hashes'])
        print(image, summary[image], flush=True)
    verify()
    runner.write(root/'summary.json', summary)
    return all(row['required'] == row['sufficient'] for row in summary.values())


def command(root, uid):
    # The kernel returns the entire isolated partition when PID 1 removes
    # this transient cgroup. Never edit another unit's properties or masks.
    return ['/usr/bin/systemd-run', '--wait', '--collect', '--slice=-.slice', f'--unit={UNIT}',
            f'--uid={uid}', '--expand-environment=no', '-p', 'AllowedCPUs=3,15', '-p', 'CPUAffinity=3',
            '-p', 'RuntimeMaxSec=13min', '-p', 'TimeoutStopSec=10s', '-p', 'NoNewPrivileges=yes',
            '-p', 'StandardInput=data', '-p', 'StandardInputData=aXNvbGF0ZWQK',  # isolated + newline
            '-p', f'ExecStartPre=+/usr/bin/tee {GROUP}/cpuset.cpus.partition',
            '/usr/bin/python3', '-B', str(Path(__file__).resolve()), '--worker', str(root.resolve())]


def launch(root):
    check_host()
    check_free()
    if root.exists() or not root.parent.is_dir():
        raise ValueError('supply a new directory in an existing parent')
    try:
        subprocess.run(['/usr/bin/sudo', *command(root, os.getuid())], check=True)
    finally:
        check_free()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--worker', action='store_true')
    mode.add_argument('--dry-run', action='store_true')
    args = parser.parse_args()
    if args.worker:
        raise SystemExit(0 if measure(args.directory) else 1)
    if args.dry_run:
        check_host()
        check_free()
        print(command(args.directory, os.getuid()))
    else:
        launch(args.directory)
