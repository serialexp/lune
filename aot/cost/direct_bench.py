"""Post-selection parity check: identical static judge caller, alternating arm order."""
import argparse
from contextlib import ExitStack
import json
from pathlib import Path
from statistics import median
import tempfile

import corpus
import direct
from packed_ir import round_trip
from packed_lower import plans
import packed_x64
from qualify import environment, trial
import smallarray


def linked(stack, root, source):
    entry = root/'entry.S'
    entry.write_text(source)
    exe, metadata = stack.enter_context(trial.compiled(entry))
    addresses, listing = corpus.linked(exe)
    return exe, addresses, listing, metadata


def measure(plan, image, cpu):
    # The witness scaffold provides decode/encode and the same reject stub
    # at entry-31. Include all padding and the actual Zig constant pool.
    data = image.data[image.start:]
    raw = '.byte '+','.join(map(str, data))
    wrapper = packed_x64.witness.emit([raw], magic=plan.magic, modulus=plan.modulus)
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        root = Path(tmp)
        ref, addresses, listing, gas_meta = linked(stack, root, packed_x64.emit(plan))
        zig, other, actual, zig_meta = linked(stack, root, wrapper)
        start = addresses['round_trip']
        if addresses != other or start % 64:
            raise ValueError('caller or entry moved')
        def caller(text):
            return [op.encoding for pc, stop in ((0x4044c8, 'call'), (0x4044db, 'sub'), (0x4044e7, 'jne'))
                    for op in smallarray.block(text, pc, stop)]
        if caller(listing) != caller(actual):
            raise ValueError('different timed caller')
        offset = start-0x400000
        binary = zig.read_bytes()
        if binary[offset:offset+len(data)] != data or binary[offset-31:offset-28] != image.data[33:36]:
            raise ValueError('image changed at link')
        arms = {'zig': zig, 'gas': ref}
        rows = []
        for i in range(8):
            order = ('zig', 'gas') if i%2 == 0 else ('gas', 'zig')
            rows.append({arm: trial.measure(arms[arm], cpu, 123456789+i) for arm in order})
        for n in trial.ROUNDS:
            print(plan.key, n, {a: round(median(row[a][n]['median_ns']['round_trip'] for row in rows), 4)
                                for a in arms}, 'ns/trip')
        return dict(key=plan.key, entry=start, body_bytes=image.end-image.start,
                    metadata=dict(zig=zig_meta, gas=gas_meta), seeds=list(range(123456789, 123456797)),
                    hashes={a: trial.digest(path.read_bytes()) for a, path in arms.items()}, rows=rows)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    parser.add_argument('cpu', type=int)
    args = parser.parse_args()
    if args.output.exists():
        parser.error('expected fresh file')
    batch = [p for p in plans(round_trip()) if p.key in (
        '8+32-rebuild-mem-early-vzu0', '8+32-byte-mem-direct-vzu0')]
    if len(batch) != 2:
        raise ValueError('missing comparison arms')
    exe = Path('.zig-cache/aot-direct')
    host = environment(args.cpu)
    images = direct.compile_all(exe, batch)
    report = [measure(p, images[p.key], args.cpu) for p in batch]
    with args.output.open('x') as out:
        json.dump(dict(cpu=args.cpu, host=host, encoder=trial.digest(exe.read_bytes()), results=report), out, indent=2)
        out.write('\n')
