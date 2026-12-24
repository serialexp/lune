"""Generate, verify and shortlist complete native implementations offline."""
import argparse
from dataclasses import asdict
from itertools import product
import json
import os
from pathlib import Path
import struct
import sys
import tempfile

import corpus
from path_score import DependencyScore, packed_paths, ryzen
from qualify import HERE, trial
from selection import Candidate, InstructionCount, evaluate, select
import smallarray

sys.path.insert(0, str(HERE.parent/'bounds'))
import search
import witness


def candidates():
    # Only the three probed packed layouts. Enumerate independently of the
    # scorer, including both cleanup choices and every reduction order.
    for first, last in ((8, 32), (16, 32), (32, 8)):
        layout = ((0, first), (40-last, last))
        patches = ('byte', 'rebuild') if first == 8 else ('byte',)
        for patch, mask, reduction, clean in product(patches, ('mem', 'reg'),
                                                     ('direct', 'divide', 'early'), (False, True)):
            ops = search.body(layout, mask, reduction, clean, patch)
            key = f'{first}+{last}-{patch}-{mask}-{reduction}-vzu{int(clean)}'
            yield Candidate(key, witness.emit(ops))


def verify(candidate):
    # One sandboxed build at a time. Validate the very same executable that
    # supplies the graph. Judge timings never reach the scorer.
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        entry = root/'entry.S'
        entry.write_text(candidate.code)
        with trial.compiled(entry) as (exe, meta):
            addresses, text = corpus.linked(exe)
            binary = exe.read_bytes()
            if (binary[0x88800:0x88820] != bytes(i^3 for i in range(16))*2 or
                    struct.unpack_from('<QQ', binary, 0x88820) != (18446743945, 1000000007)):
                raise ValueError('unexpected linked constants')
            listing = root/'linked.txt'
            listing.write_text(text)
            record = dict(binary=trial.digest(binary), disassembly=trial.digest(text.encode()), addresses=addresses)
            graph = smallarray.trace(listing, record)
            trial.measure(exe, min(os.sched_getaffinity(0)), 123456789)
            return graph


def emit(root, selection, scorer, margin, profile):
    root.mkdir(mode=0o700)
    rows = []
    for record in (*selection.ranked, *selection.unsupported):
        candidate = record.candidate
        directory = root/candidate.key
        directory.mkdir()
        (directory/'entry.S').write_text(candidate.code)
        rows.append(dict(key=candidate.key, source=trial.digest(candidate.code.encode()),
                         binary=record.binary, body_bytes=record.body_bytes,
                         instructions=record.instructions, score=asdict(record.score)))
    report = dict(schema='offline-selection-v1', scorer=scorer.version, unit=scorer.unit,
                  profile=profile, margin=margin, candidates=rows,
                  shortlist=[r.candidate.key for r in selection.shortlist],
                  unsupported=[r.candidate.key for r in selection.unsupported])
    # A report is the completion marker. Unsupported is never a high cost.
    with (root/'selection.json').open('x') as out:
        json.dump(report, out, indent=2, sort_keys=True, allow_nan=False)
        out.write('\n')
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    parser.add_argument('--model', choices=('dependency', 'count', 'both'), default='dependency')
    parser.add_argument('--archive', type=Path, default=HERE.parents[2]/'codec-trial-runs')
    args = parser.parse_args()
    if args.output.exists() or not args.output.parent.is_dir():
        parser.error('expected fresh output directory in an existing parent')
    models = {}
    if args.model in ('dependency', 'both'):
        profile = ryzen(args.archive)
        models['dependency'] = DependencyScore(profile, packed_paths), 1, profile.source
    if args.model in ('count', 'both'):
        models['count'] = InstructionCount(), 0, None
    records = evaluate(candidates(), verify, {k: v[0] for k, v in models.items()})
    if args.model == 'both':
        args.output.mkdir(mode=0o700)
    for key, (scorer, margin, source) in models.items():
        selection = select(records[key], margin)
        root = args.output/key if args.model == 'both' else args.output
        report = emit(root, selection, scorer, margin, source)
        print(scorer.version, len(report['candidates']), 'verified,', len(report['unsupported']), 'unsupported')
        for r in selection.shortlist:
            print(f'{r.score.estimate:.3f}', scorer.unit, r.candidate.key, r.score.bottleneck)


if __name__ == '__main__':
    main()
