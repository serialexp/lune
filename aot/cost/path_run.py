"""Isolated acquisition for the separated-reader experiment."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path

import isolated
import readers
import qualify
import runner
import timed

SOURCES = ('path_run.py', 'probe_driver.c', 'measure.h', 'timed.py',
           'qualify.py', 'isolated.py', 'probes.py', 'interactions.py', '../blind/paired.py')
FILES = ('probes', 'linked.txt', 'clock.json')


def hashes(root, image):
    files = (*FILES, image.ASSEMBLY)
    sources = (*SOURCES, *image.SOURCES)
    return {name: sha256((directory/name).read_bytes()).hexdigest()
            for directory, names in ((root, files), (qualify.HERE, sources)) for name in names}


def collect(root, image):
    isolated.check_host()
    reservation = isolated.verify()
    root.mkdir(mode=0o700)
    cpu = isolated.CPU
    cases, flags = image.build(root)
    clock = qualify.collect(cpu, False, runner.ATTEMPTS)
    runner.write(root/'clock.json', clock)
    if not clock['summary']['qualified'] or clock['target'] != qualify.TARGET or clock['forced_fallback']:
        raise ValueError('unqualified controls')
    env = clock['environment']
    expected = [image.reference(case, timed.TRIPS) for case in image.cases()]
    rounds = timed.schedule(len(cases)//2)
    manifest = dict(image=image.NAME, cases=cases, flags=flags, environment=env,
                    scenario='isolated-smt-idle', reservation=reservation, context_rounds=rounds,
                    hashes=hashes(root, image), expected=[sha256(v).hexdigest() for v in expected])
    path = root/'manifest.json'
    runner.write(path, manifest)
    frozen = sha256(path.read_bytes()).hexdigest()
    stats = [timed.Context(i, env['model name'], qualify.TARGET) for i in range(len(cases)//2)]
    digest = sha256()
    with (root/'runs.jsonl').open('xb') as stream:
        for i, row in enumerate(rounds):
            if isolated.verify() != reservation or qualify.environment(cpu) != env:
                raise ValueError('environment drift')
            for c in row:
                pair = []
                for j in timed.order(c, i):
                    run = timed.observe(root/'probes', j, cases[j], expected[j], cpu, 15, False)
                    line = (json.dumps(dict(run, context=c, repetition=i))+'\n').encode()
                    digest.update(line)
                    stream.write(line)
                    pair.append(run)
                stats[c].add(i, pair)
            stream.flush()
    if (isolated.verify() != reservation or qualify.environment(cpu) != env or
            hashes(root, image) != manifest['hashes'] or sha256(path.read_bytes()).hexdigest() != frozen):
        raise ValueError('path experiment drift')
    summary = [s.summary() for s in stats]
    runner.write(root/'summary.json', dict(contexts=summary, manifest=frozen, runs=digest.hexdigest()))
    if not all(r['sufficient_pairs'] for r in summary):
        raise ValueError('insufficient pairs')


def command(root):
    argv = isolated.command(root, os.getuid())
    argv[argv.index(str(Path(isolated.__file__).resolve()))] = str(Path(__file__).resolve())
    return argv


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--worker', action='store_true')
    args = parser.parse_args()
    if args.worker:
        collect(args.directory, readers)
    else:
        isolated.check_host()
        isolated.check_free()
        if args.directory.exists() or not args.directory.parent.is_dir():
            raise ValueError('expected fresh archive path')
        print(json.dumps(command(args.directory)))
