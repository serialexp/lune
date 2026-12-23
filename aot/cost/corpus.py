"""Rebuild the fixed, previously judged examples inside the original sandbox."""
import argparse
import json
from pathlib import Path
import re
import secrets

from qualify import HERE, trial

ENTRIES = ('agy-03', 'agy-3h2kfs8v', 'claude-01', 'claude-2l9jva78', 'codex-01',
           'codex-02', 'codex-_s8yjc9f', 'grok-03', 'synthesis-claude-01') + tuple(
    'bounds-v1/' + name for name in (
        'div', 'early', 'early-clean-direct', 'early-direct', 'rebuilt', 'register', 'short',
        *(size + '-' + method for size in ('16+32', '32+16', '32+32', '32+8')
          for method in ('direct', 'divide'))))


def linked(exe):
    def tool(name, *args):
        return trial.sandbox(['/usr/bin/'+name, *args, '/judge'], {'judge': exe}, tools=True)
    symbols = tool('nm', '-n', '--defined-only')
    positions = {name: int(addr, 16) for addr, name in re.findall(
        r'^([0-9a-f]+) [Tt] (\S+)$', symbols, re.M)}
    addresses = {name: positions[name] for name in ('main', *trial.MODES)}
    start = min(addresses.values())
    # Include the contestant's trailing helpers and the entire judge caller.
    stop = max(addresses.values()) + 8192
    code = tool('objdump', '-d', '-Mintel', f'--start-address={start}', f'--stop-address={stop}')
    for name in trial.MODES:
        if not re.search(rf'call\s+[0-9a-f]+ <{name}>', code):
            raise ValueError(f'caller missing for {name}')
    return addresses, code


def snapshot(root, name, archive=None):
    source, = (root/name).glob('entry.[cS]')
    with trial.compiled(source) as (exe, meta):
        addresses, code = linked(exe)
        binary = exe.read_bytes()
        if archive:
            dest = archive/name
            dest.mkdir(parents=True)
            (dest/'linked.txt').write_text(code)
            (dest/'judge.elf').write_bytes(binary)
        return dict(source=meta['entry_sha256'], binary=trial.digest(binary),
                    disassembly=trial.digest(code.encode()), addresses=addresses)


def manifest(root, commitment, archive=None):
    return dict(version=1, gcc='13.3.0', flags=trial.FLAGS, seed=123456789,
                holdout_commitment=commitment, sizes=list(trial.ROUNDS),
                generator=trial.digest((HERE/'split.py').read_bytes()),
                packet={k: trial.digest(v) for k, v in trial.packet().items()},
                judge=trial.digest((trial.HERE/'judge.c').read_bytes()),
                candidates={name: snapshot(root, name, archive) for name in ENTRIES})


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['freeze', 'verify'])
    parser.add_argument('root', type=Path)
    parser.add_argument('archive', type=Path)
    parser.add_argument('manifest', type=Path)
    args = parser.parse_args()
    seed = args.archive/'holdout.bin'
    if args.action == 'freeze':
        args.archive.mkdir(mode=0o700)
        seed.write_bytes(secrets.token_bytes(32))
        result = manifest(args.root, trial.digest(seed.read_bytes()), args.archive)
        with args.manifest.open('x') as f:
            json.dump(result, f, indent=2, sort_keys=True)
            f.write('\n')
    else:
        expected = json.loads(args.manifest.read_text())
        if expected != manifest(args.root, trial.digest(seed.read_bytes())):
            raise ValueError('corpus drift')
        for name, entry in expected['candidates'].items():
            for key, path in [('binary', 'judge.elf'), ('disassembly', 'linked.txt')]:
                if trial.digest((args.archive/name/path).read_bytes()) != entry[key]:
                    raise ValueError(f'archive drift: {name}/{path}')
    print(args.action, len(ENTRIES), 'known candidates')
