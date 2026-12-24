"""Build and check the public P1 probe image. No private seeds or cycle fitting."""
import argparse
import json
from pathlib import Path
import re
import struct
import subprocess

from qualify import FLAGS, HERE, trial
import split
import interactions
import operands

LANES = ('r8', 'r9', 'r10', 'r11', 'r12', 'r13', 'r14', 'r15')
MASK = (1 << 64) - 1
SOURCE = 0x13579bdf
COUNTS = (1, 2, 17)


def cases():
    for kind in split.AXES:
        for pair in split.pairs(kind):
            for spec in pair:
                yield kind, spec


IMAGES = {'public': cases, 'interactions': interactions.cases, 'operands': operands.cases}


def body(kind, spec):
    if kind in operands.KINDS:
        return operands.body(kind, spec)
    if kind not in split.AXES:
        return interactions.body(kind, spec)
    op, count, offset, variant = spec
    if kind == 'forward':
        store, load, delta = op
        addr = 256 + offset
        target = 'BYTE PTR' if store == 1 else 'QWORD PTR'
        value = 'al' if store == 1 else 'rax'
        result = 'eax' if load == 4 else 'rax'
        width = 'DWORD PTR' if load == 4 else 'QWORD PTR'
        return 0, [f'mov {target} [rdi+{addr:#x}],{value}',
                   *(f'add {r},rcx' for r in LANES[:count]),
                   f'mov {result},{width} [rdi+{addr+delta+variant:#x}]']
    lanes, length = {'port': (count, count*variant), 'latency': (variant, count),
                     'front': (8, count)}[kind]
    # Reverse the front-end rotation to keep eight-lane port cases distinct.
    registers = LANES[::-1] if kind == 'front' else LANES
    suffix = {'bswap': '', 'ror': ',0x7'}.get(op, ',rcx')
    return offset + (variant if kind == 'front' else 0), [
        f'{op} {registers[i % lanes]}{suffix}' for i in range(length)]


def assembly(entries):
    # Otherwise GCC's random temporary object name leaks into the ELF symbol table.
    yield '.file "probes.S"\n.intel_syntax noprefix\n.text'
    regs = (*LANES, 'rax')
    for i, (kind, spec) in enumerate(entries):
        offset, ops = body(kind, spec)
        yield f'.balign 64\nprobe{i}:'
        for reg in LANES[4:]:
            yield f'push {reg}'
        for k, reg in enumerate(regs):
            yield f'mov {reg},[rsi+{8*k}]'
        after = []
        if kind == 'division':
            yield f'counter{i}:\nmov r15,rdx'
        elif kind not in split.AXES and kind not in operands.KINDS:
            before, after = interactions.setup(kind, spec)
            yield from before
        yield f'mov ecx,{SOURCE}\n.balign 64\n.fill {offset},1,0x90\nloop{i}:'
        for op in ops:
            yield f'{op}{i}' if op in ('call helper', 'je end') else op
        counter = 'r15' if kind == 'division' else 'rdx'
        yield f'dec {counter}\njnz loop{i}\nend{i}:'
        yield from after
        for k, reg in enumerate(regs):
            yield f'mov [rsi+{8*k}],{reg}'
        for reg in reversed(LANES[4:]):
            yield f'pop {reg}'
        yield 'ret'
        if 'call helper' in ops:
            yield f'.balign 64\nhelper{i}:\nadd rax,rcx\nret'
    yield '.section .rodata\n.balign 8\n.global probes,probe_count\nprobes:'
    for i in range(len(entries)):
        yield f'.quad probe{i}'
    yield f'probe_count: .quad {len(entries)}\n.section .note.GNU-stack,"",@progbits'


def reference(kind, spec, rounds):
    state = [0x1020304050607081 + 2*k for k in range(9)]
    if kind in operands.KINDS:
        operands.apply(kind, spec, rounds, state, SOURCE)
        return struct.pack('<9Q', *state) + interactions.initial()
    if kind not in split.AXES:
        return interactions.reference(kind, spec, rounds, state, SOURCE)
    op, count, offset, variant = spec
    page = bytearray([0xa5])*4096
    if kind == 'forward':
        width, load, delta = op
        addr = 256 + offset
        start = addr + delta + variant
        # Each byte either stays put, shifts toward an edge of the stored
        # range, or comes from constant surroundings. After eight loads
        # the register is fixed; one more store brings the page up to date.
        for _ in range(min(rounds, 9)):
            page[addr:addr+width] = state[8].to_bytes(8, 'little')[:width]
            state[8] = int.from_bytes(page[start:start+load], 'little')
        for i in range(count):
            state[i] += rounds*SOURCE
    else:
        for i in range(8):
            if kind == 'port':
                repeats = variant if i < count else 0
            elif kind == 'front':
                repeats = count//8
            else:
                repeats = count//variant if i < variant else 0
            n = rounds*repeats
            x = state[i]
            if op == 'add':
                x += SOURCE*n
            elif op == 'imul':
                x *= pow(SOURCE, n, 1 << 64)
            elif op == 'xor' and n%2:
                x ^= SOURCE
            elif op == 'bswap' and n%2:
                x = int.from_bytes(x.to_bytes(8, 'little'), 'big')
            elif op == 'ror':
                shift = 7*n % 64
                x = (x >> shift) | (x << (64-shift))
            state[i] = x & MASK
    return struct.pack('<9Q', *state) + page


def inspect(text, entries):
    labels = {name: int(addr, 16) for addr, name in re.findall(
        r'^([0-9a-f]+) <(loop\d+|end\d+|helper\d+|counter\d+)>:', text, re.M)}
    decoded = {}
    for line in text.splitlines():
        fields = line.split('\t')
        if len(fields) == 3 and fields[0].strip().endswith(':'):
            decoded[int(fields[0].strip()[:-1], 16)] = (bytes.fromhex(fields[1]), ' '.join(fields[2].split()))
    seen, rows = set(), []
    for i, (kind, spec) in enumerate(entries):
        start, end = labels[f'loop{i}'], labels[f'end{i}']
        offset, ops = body(kind, spec)
        if start%64 != offset:
            raise ValueError(f'bad placement: {i}')

        def check(pc, expected):
            data, actual = decoded[pc]
            if actual != expected:
                raise ValueError(f'probe {i}: {actual} != {expected}')
            return pc + len(data)

        extra = {}
        calls = ops.count('call helper')
        if calls:
            helper = labels[f'helper{i}']
            if helper <= end or helper%64:
                raise ValueError(f'bad helper placement: {i}')
            limit = check(check(helper, 'add rax,rcx'), 'ret')
            extra = dict(helper=helper, helper_size=limit-helper, calls=calls)
        pc = start
        if kind == 'division':
            check(labels[f'counter{i}'], 'mov r15,rdx')
        decrement = 'dec r15' if kind == 'division' else 'dec rdx'
        for expected in [*ops, decrement, f'jne {start:x} <loop{i}>']:
            if expected == 'call helper':
                expected = f'call {helper:x} <helper{i}>'
            elif expected == 'je end':
                expected = f'je {end:x} <end{i}>'
            pc = check(pc, expected)
        key = offset, tuple(ops)
        if pc != end or key in seen:
            raise ValueError(f'duplicate or invalid extent: {i}')
        seen.add(key)
        rows.append(dict(kind=kind, spec=spec, address=start, size=end-start,
                         instructions=len(ops)+2+2*calls, **extra))
    return rows


def check_dispatch(text, output, count):
    symbols = {int(i): int(addr, 16) for addr, i in re.findall(
        r'^([0-9a-f]+) <probe(\d+)>:', text, re.M)}
    for i, pointer in enumerate(struct.unpack_from(f'<{count}Q', output)):
        if pointer != symbols[i]:
            raise ValueError(f'wrong dispatch target: {i}')
    return count*8


def build(root, *, timed=False, image='public'):
    frozen = json.loads((HERE/'corpus.json').read_text())
    if trial.digest((HERE/'split.py').read_bytes()) != frozen['generator']:
        raise ValueError('descriptor generator drift')
    if image not in IMAGES:
        raise ValueError('unknown probe image')
    diagnostic = image != 'public'
    entries = list(IMAGES[image]())
    if not entries or len(entries)%2 or len(entries) > 256:
        raise ValueError('invalid image size')
    asm, exe = root/'probes.S', root/'probes'
    asm.write_text('\n'.join(assembly(entries)) + '\n')
    flags = FLAGS + (['-DTIMED'] if timed else [])
    if diagnostic:
        flags += ['-DINTERACTIONS', f'-DEXPECTED_COUNT={len(entries)}']
    subprocess.run([trial.GCC, *flags, HERE/'probe_driver.c', asm, '-o', exe], check=True)
    text = subprocess.check_output(['objdump', '-dw', '-Mintel', exe], text=True)
    rows = inspect(text, entries)
    (root/'linked.txt').write_text(text[text.index('Disassembly of section'):])
    output = subprocess.check_output([exe], timeout=10)
    pos = check_dispatch(text, output, len(entries))
    for i, entry in enumerate(entries):
        rows[i]['entry'] = struct.unpack_from('<Q', output, i*8)[0]
        for n in COUNTS:
            expected = reference(*entry, n)
            if output[pos:pos+len(expected)] != expected:
                raise ValueError(f'wrong state or page: probe {i}, count {n}')
            pos += len(expected)
    if len(output) != pos:
        raise ValueError('extra output')
    sources = [HERE/'split.py', HERE/'probes.py', HERE/'probe_driver.c', asm, exe, root/'linked.txt']
    if diagnostic:
        sources.append(HERE/'interactions.py')
        if image == 'operands':
            sources.append(HERE/'operands.py')
        else:
            sources.extend(HERE/name for name in ('frontend.py', 'readiness.py'))
    if timed:
        sources.extend(HERE/name for name in ('measure.h', 'qualify.py', 'timed.py', '../blind/paired.py'))
    return dict(version=1, image=image, diagnostic=diagnostic, timed=timed, flags=flags, cases=rows, counts=COUNTS,
                gcc=subprocess.check_output([trial.GCC, '-dumpfullversion'], text=True).strip(),
                hashes={p.name: trial.digest(p.read_bytes()) for p in sources})


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--image', choices=IMAGES, default='public')
    args = parser.parse_args()
    args.directory.mkdir(mode=0o700)
    report = build(args.directory, image=args.image)
    (args.directory/'manifest.json').write_text(json.dumps(report, indent=2)+'\n')
    print(len(report['cases']), 'public probes verified', report['hashes'])
