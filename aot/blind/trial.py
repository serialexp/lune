"""Manual, packet-only codec trial. Never launches or contacts a model."""
import argparse
from contextlib import contextmanager
import hashlib
import json
from pathlib import Path
import secrets
import statistics
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
PUBLIC = ('TASK.md', 'codec.h')
FLAGS = ['-O3', '-std=gnu17', '-march=x86-64-v3', '-fno-lto', '-falign-functions=64']
GCC = '/usr/bin/gcc'
MODES = ('decode', 'encode', 'round_trip')
ROUNDS = (50_000, 1_000_000)
LIMIT = 1 << 20


def packet():
    return {name: (HERE / 'packet' / name).read_bytes() for name in PUBLIC}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def export(target):
    target = target.resolve()
    if (HERE.parents[1] == target or HERE.parents[1] in target.parents):
        raise ValueError('export outside the checkout')
    target.mkdir(mode=0o700)
    for name, data in packet().items():
        (target / name).write_bytes(data)


def sandbox(command, files, *, tools=False, output=None, cpu=None):
    # Bind individual regular files, never the source directory. The only
    # writable host inode (if any) is an empty file in private scratch.
    argv = ['/usr/bin/bwrap', '--unshare-all', '--unshare-user', '--disable-userns',
            '--new-session', '--die-with-parent', '--cap-drop', 'ALL', '--clearenv',
            '--setenv', 'PATH', '/usr/bin', '--setenv', 'LC_ALL', 'C',
            '--size', str(64 << 20), '--tmpfs', '/tmp', '--chdir', '/tmp']
    if tools:
        for path in ('/usr/include', '/usr/lib/gcc', '/usr/libexec/gcc',
                     '/usr/lib/x86_64-linux-gnu', '/usr/lib64'):
            argv += ['--ro-bind', path, path]
        for tool in ('gcc', 'ld', 'as', 'nm', 'objdump', 'readelf'):
            path = '/usr/bin/' + tool
            argv += ['--ro-bind', path, path]
        argv += ['--symlink', 'usr/lib', '/lib', '--symlink', 'usr/lib64', '/lib64',
                 '--dev', '/dev']
    for name, path in files.items():
        argv += ['--ro-bind', str(path), '/' + name]
    if output is not None:
        output.touch(mode=0o700, exist_ok=False)
        argv += ['--bind', str(output), '/product']
    argv += ['--remount-ro', '/', '--', *command]
    if cpu is not None:
        argv = ['/usr/bin/taskset', '-c', str(cpu), *argv]
    argv = ['/usr/bin/prlimit', '--as=536870912', '--cpu=10', '--core=0',
            '--fsize=4194304', '--nofile=64',
            '--', *argv]
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        result = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=out, stderr=err,
                                timeout=45, env={'PATH': '/usr/bin'})
        if result.returncode:
            err.seek(0)
            raise ValueError(f'sandbox exit {result.returncode}: {err.read(2048)!r}')
        out.seek(0)
        data = out.read(LIMIT + 1)
        if len(data) > LIMIT:
            raise ValueError('excessive output')
        return data.decode('utf-8')


def inspect_object(obj):
    def tool(name, *args):
        return sandbox(['/usr/bin/' + name, *args, '/entry.o'], {'entry.o': obj}, tools=True)
    symbols = tool('nm', '-g', '--format=posix').splitlines()
    exports = set()
    for row in symbols:
        name, kind, *_ = row.split()
        if kind == 'U' and name in ('memcpy', 'memmove', 'memcmp', 'memset'):
            continue
        if kind != 'T':
            raise ValueError('unexpected symbol')
        exports.add(name)
    if exports != set(MODES):
        raise ValueError('expected three ABI exports')
    sections = tool('readelf', '-SW')
    if any(s in sections for s in ('.init', '.fini', '.ctors', '.dtors', '.preinit')):
        raise ValueError('unexpected lifecycle section')
    return tool('objdump', '-dr', '-Mintel')


def summarize(text):
    rows = {n: {name: [] for name in MODES} for n in ROUNDS}
    for line in text.splitlines():
        n, mode, elapsed = map(int, line.split())
        if n not in rows or not 0 <= mode < len(MODES) or elapsed <= 0:
            raise ValueError('invalid timing')
        rows[n][MODES[mode]].append(elapsed)
    scores = {}
    for n, groups in rows.items():
        if any(len(v) != 13 for v in groups.values()):
            raise ValueError('incomplete timing samples')
        med = {key: statistics.median(v) / n for key, v in groups.items()}
        scores[n] = {'median_ns': med, 'callable_ns': med['decode'] + med['encode'],
                     'range_ns': {k: [min(v)/n, max(v)/n] for k, v in groups.items()},
                     'raw_batch_ns': groups}
    return scores


@contextmanager
def compiled(source):
    if source.name not in ('entry.c', 'entry.S') or not source.is_file() or source.is_symlink():
        raise ValueError('expected regular entry.c or entry.S')
    with source.open('rb') as stream:
        data = stream.read(LIMIT + 1)
    if len(data) > LIMIT:
        raise ValueError('oversized source')
    version = sandbox([GCC, '-dumpfullversion'], {}, tools=True).strip()
    if version != '13.3.0':
        raise ValueError('wrong trial toolchain')
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        src, obj, exe = root / source.name, root / 'entry.o', root / 'judge'
        src.write_bytes(data)
        header = HERE / 'packet' / 'codec.h'
        sandbox([GCC, *FLAGS, '-c', '/' + source.name, '-o', '/product'],
                {source.name: src, 'codec.h': header}, tools=True, output=obj)
        disassembly = inspect_object(obj)
        sandbox([GCC, *FLAGS, '-static', '-Wl,-z,noexecstack', '/judge.c', '/entry.o',
                 '-o', '/product'], {'judge.c': HERE / 'judge.c', 'codec.h': header,
                                    'entry.o': obj}, tools=True, output=exe)
        yield exe, {'gcc': version, 'flags': FLAGS, 'entry_sha256': digest(data),
                    'packet_sha256': {k: digest(v) for k, v in packet().items()},
                    'judge_sha256': digest((HERE / 'judge.c').read_bytes()),
                    'disassembly': disassembly}


def measure(exe, cpu, seed):
    return summarize(sandbox(['/judge', str(seed)], {'judge': exe}, cpu=cpu))


def evaluate(source, cpu, seed):
    with compiled(source) as (exe, metadata):
        return dict(metadata, scores=measure(exe, cpu, seed), seed=seed, logical_cpu=cpu)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='action', required=True)
    commands.add_parser('export').add_argument('directory', type=Path)
    run = commands.add_parser('score')
    run.add_argument('source', type=Path)
    run.add_argument('report', type=Path)
    run.add_argument('--model', required=True)
    run.add_argument('--cpu', type=int, required=True)
    run.add_argument('--seed', type=int)
    run.add_argument('--provenance', choices=['blind', 'historical', 'synthesis', 'control'], required=True)
    args = parser.parse_args()
    if args.action == 'export':
        export(args.directory)
        return
    seed = args.seed if args.seed is not None else secrets.randbelow(2**32-1) + 1
    if not 0 < seed < 2**32:
        parser.error('seed must be a positive uint32')
    result = evaluate(args.source, args.cpu, seed)
    result.update(model=args.model, provenance=args.provenance, status='pending manual audit')
    with args.report.open('x') as report:
        json.dump(result, report, indent=2)
    for n, row in result['scores'].items():
        print(f"{n}: callable {row['callable_ns']:.3f} ns; round trip {row['median_ns']['round_trip']:.3f} ns")


if __name__ == '__main__':
    main()
