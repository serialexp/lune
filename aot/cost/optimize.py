"""Generate, verify and shortlist complete native implementations offline."""
import argparse
from dataclasses import asdict
import json
import os
from pathlib import Path
import struct
import tempfile

import corpus
import direct
from path_score import DependencyScore, packed_paths, ryzen
from qualify import HERE, trial
from selection import Candidate, InstructionCount, evaluate, select
import smallarray

from packed_ir import round_trip
from packed_lower import plans
from packed_x64 import emit as assembly


def candidates():
    for plan in plans(round_trip()):
        yield Candidate(plan.key, assembly(plan))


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


def emit(root, selection, scorer, margin, profile, images=None):
    root.mkdir(mode=0o700)
    rows = []
    for record in (*selection.ranked, *selection.unsupported):
        candidate = record.candidate
        directory = root/candidate.key
        directory.mkdir()
        if images is not None:
            image = images[candidate.key]
            (directory/'round_trip.bin').write_bytes(image.data)
        if candidate.code:
            (directory/'entry.S').write_text(candidate.code)
        rows.append(dict(key=candidate.key, source=trial.digest(candidate.code.encode()) if candidate.code else None,
                         binary=record.binary, body_bytes=record.body_bytes,
                         instructions=record.instructions, score=asdict(record.score)))
    report = dict(schema='offline-selection-v1', scorer=scorer.version, unit=scorer.unit,
                  profile=profile, margin=margin, candidates=rows,
                  shortlist=[r.candidate.key for r in selection.shortlist],
                  unsupported=[r.candidate.key for r in selection.unsupported])
    if images is not None:
        report['backend'] = 'zig-direct-v1'
        for row in rows:
            image = images[row['key']]
            row.update(entry=image.start, end=image.end)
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
    parser.add_argument('--direct', type=Path, help='Zig plan encoder executable')
    parser.add_argument('--compare', action='store_true', help='also check the sandboxed assembly witness')
    args = parser.parse_args()
    if args.compare and not args.direct:
        parser.error('--compare requires --direct')
    if args.output.exists() or not args.output.parent.is_dir():
        parser.error('expected fresh output directory in an existing parent')
    models = {}
    if args.model in ('dependency', 'both'):
        profile = ryzen(args.archive)
        models['dependency'] = DependencyScore(profile, packed_paths), 1, profile.source
    if args.model in ('count', 'both'):
        models['count'] = InstructionCount(), 0, None
    images = None
    entries, check = candidates(), verify
    if args.direct:
        batch = list(plans(round_trip()))
        images = direct.compile_all(args.direct, batch)
        entries = (Candidate(p.key, assembly(p) if args.compare else '') for p in batch)

        def check(candidate):
            trace = direct.trace(images[candidate.key])
            if args.compare:
                direct.compare(trace, verify(candidate))
            return trace

    records = evaluate(entries, check, {k: v[0] for k, v in models.items()})
    if args.model == 'both':
        args.output.mkdir(mode=0o700)
    for key, (scorer, margin, source) in models.items():
        selection = select(records[key], margin)
        root = args.output/key if args.model == 'both' else args.output
        report = emit(root, selection, scorer, margin, source, images)
        print(scorer.version, len(report['candidates']), 'verified,', len(report['unsupported']), 'unsupported')
        for r in selection.shortlist:
            print(f'{r.score.estimate:.3f}', scorer.unit, r.candidate.key, r.score.bottleneck)


if __name__ == '__main__':
    main()
