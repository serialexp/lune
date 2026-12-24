"""Matched consumer cuts in the frozen 8+32 reader path. Not candidate code."""
import argparse
from dataclasses import asdict, dataclass, replace
import json
from pathlib import Path
import re
import struct
import subprocess
import sys

import interactions
import isolated
import path_run
import probes
from qualify import FLAGS, HERE, trial
import readers

NAME = 'consumers-v1'
ASSEMBLY = 'consumers.S'
SOURCES = ('consumers.py', 'readers.py', 'mixed_probes.py')
NOP = {2: '66 90', 5: '0f 1f 44 00 00', 8: '0f 1f 84 00 00 00 00 00',
       9: '66 0f 1f 84 00 00 00 00 00'}
# Slots in readers.body: replace each with one NOP of the original length.
PADDING = {
    'first-stores': (4, 6), 'tail-stores': (10, 12), 'vector-stores': (4, 6, 10, 12),
    'all-output-stores': (4, 6, 10, 12, 15), 'vector-branch': (19,), 'header-branch': (17,),
    'branches': (17, 19), 'checks': (16, 17, 18, 19),
    'stores-and-checks': (4, 6, 10, 12, 15, 16, 17, 18, 19),
}
CUTS = ('shuffle-input', 'store-data', 'check-input', 'store-and-check', *PADDING,
        'redirect-first', 'redirect-second', 'redirect-both')


@dataclass(frozen=True)
class Case:
    offset: int
    overlap: bool
    cut: str = 'original'


def pairs():
    for offset in (0, 16, 32, 48):
        for cut in CUTS:
            for overlap in (True, False):
                a = Case(offset, overlap)
                yield cut, a, replace(a, cut=cut)


def cases():
    for _, a, b in pairs():
        yield a
        yield b


def body(c):
    if c.cut not in ('original', *CUTS):
        raise ValueError('unknown intervention')
    ops = readers.body(readers.Case(c.offset, 8, 'shuffle', c.overlap))
    # xmm3 holds an independent qword; xmm4 its shuffled form. ymm5 is zero.
    if c.cut == 'shuffle-input':
        ops[3] = ops[3].replace('xmm0', 'xmm3')
        ops[7] = 'vpxor xmm2,xmm1,xmm3'
    if c.cut in ('store-data', 'store-and-check'):
        ops[4] = 'vmovq QWORD PTR [rdi+0x200],xmm4'
        ops[6] = 'vmovq QWORD PTR [rdi+0x402],xmm3'
    if c.cut in ('check-input', 'store-and-check'):
        ops[14] = 'vpor ymm2,ymm5,ymm1'
    if c.cut in ('redirect-first', 'redirect-both'):
        ops[2] = 'vmovq xmm0,QWORD PTR [rdx+0x2]'
    if c.cut in ('redirect-second', 'redirect-both'):
        ops[20] = 'movbe eax,DWORD PTR [rdx+0x2]'
    for i in PADDING.get(c.cut, ()):
        ops[i] = NOP[{15: 9, 16: 5, 17: 2, 18: 5, 19: 2}.get(i, 8)]
    return ops


def assembly(entries):
    yield '.file "consumers.S"\n.intel_syntax noprefix\n.text'
    for i, c in enumerate(entries):
        yield f'.balign 64\nprobe{i}:\nmov r10,rdx\nlea rdx,[rdi+192]\nmov WORD PTR [rdi],0xa00'
        yield 'vmovq xmm3,[rdi+256]\nvpshufb xmm4,xmm3,[rip+swapmask]\nvpxor ymm5,ymm5,ymm5'
        yield f'.balign 64\n.fill {c.offset},1,0x90\nloop{i}:'
        for op in body(c):
            if op in NOP.values():
                yield '.byte '+','.join('0x'+b for b in op.split())
            else:
                yield op+str(i) if op == 'jne reject' else op
        yield f'dec r10\njnz loop{i}\nend{i}:\nmov [rsi],rax\nvzeroupper\nret\nreject{i}:\nud2'
    yield '.section .rodata\n.balign 64\nswapmask:'
    yield '.byte '+','.join(str((i%16)^3) for i in range(32))
    yield '.global probes,probe_count\nprobes:'
    for i in range(len(entries)):
        yield f'.quad probe{i}'
    yield f'probe_count: .quad {len(entries)}\n.section .note.GNU-stack,"",@progbits'


def reference(c, n):
    # Every trip overwrites the same locations. Last counter byte is one.
    page = interactions.initial()
    page[:2] = b'\0\x0a'
    page[2 if c.overlap else 66] = 1
    first = 194 if c.cut in ('redirect-first', 'redirect-both') else 2
    second = 194 if c.cut in ('redirect-second', 'redirect-both') else 2
    if c.cut in ('shuffle-input', 'store-data', 'store-and-check'):
        first = 256
    if c.cut not in ('all-output-stores', 'stores-and-checks'):
        page[1024:1026] = page[:2]
    if c.cut not in ('vector-stores', 'all-output-stores', 'stores-and-checks'):
        for start, src, size, skip in ((0, first, 8, 'first-stores'), (8, 10, 32, 'tail-stores')):
            if c.cut != skip:
                page[1026+start:1026+start+size] = page[src:src+size]
                for j in range(0, size, 4):
                    page[512+start+j:516+start+j] = page[src+j:src+j+4][::-1]
    state = [0x1020304050607081+2*k for k in range(9)]
    state[0] = int.from_bytes(page[second:second+4], 'big')
    return struct.pack('<9Q', *state)+page


def inspect(text, entries):
    labels = {name: int(addr, 16) for addr, name in re.findall(r'^([0-9a-f]+) <(\w+)>:', text, re.M)}
    code = {}
    for line in text.splitlines():
        fields = line.split('\t')
        if len(fields) == 3 and fields[0].strip().endswith(':'):
            code[int(fields[0].strip()[:-1], 16)] = bytes.fromhex(fields[1]), ' '.join(fields[2].split())
    rows = []
    previous = None
    for i, c in enumerate(entries):
        pc = start = labels[f'loop{i}']
        ops = body(c) + ['dec r10', f'jne {start:x} <loop{i}>']
        sizes = []
        for expected in ops:
            raw, actual = code[pc]
            sizes.append(len(raw))
            pc += len(raw)
            if expected in NOP.values():
                if raw != bytes.fromhex(expected):
                    raise ValueError('wrong padding instruction')
                continue
            if 'swapmask' in expected:
                mask = labels['swapmask']
                expected = expected.replace('swapmask', hex(mask-pc)) + f' # {mask:x} <swapmask>'
            if expected == 'jne reject':
                expected = f"jne {labels[f'reject{i}']:x} <reject{i}>"
            if actual != expected:
                raise ValueError(f'{i}: {actual} != {expected}')
        if start%64 != c.offset or pc != labels[f'end{i}']:
            raise ValueError('wrong loop extent or placement')
        if i%2 and sizes != previous:
            raise ValueError('unmatched instruction boundaries')
        previous = sizes
        rows.append(dict(**asdict(c), entry=labels[f'probe{i}'], address=start,
                         size=pc-start, instructions=len(ops)))
    return rows


def build(root):
    entries = list(cases())
    asm, exe = root/ASSEMBLY, root/'probes'
    asm.write_text('\n'.join(assembly(entries))+'\n')
    flags = [*FLAGS, '-DTIMED', '-DINTERACTIONS', f'-DEXPECTED_COUNT={len(entries)}']
    subprocess.run([trial.GCC, *flags, HERE/'probe_driver.c', asm, '-o', exe], check=True)
    text = subprocess.check_output(['objdump', '-dw', '-Mintel', exe], text=True)
    symbols = subprocess.check_output(['nm', '-n', exe], text=True)
    addr, = re.findall(r'^([0-9a-f]+) r swapmask$', symbols, re.M)
    text = text[text.index('Disassembly of section'):] + f'\n{addr} <swapmask>:\n'
    (root/'linked.txt').write_text(text)
    rows = inspect(text, entries)
    output = subprocess.check_output([exe], timeout=10)
    pos = probes.check_dispatch(text, output, len(entries))
    for i, entry in enumerate(entries):
        for count in probes.COUNTS:
            data = reference(entry, count)
            if output[pos:pos+len(data)] != data:
                raise ValueError(f'wrong output for {i} at {count}')
            pos += len(data)
    if pos != len(output):
        raise ValueError('trailing output')
    return rows, flags

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--worker', action='store_true')
    args = parser.parse_args()
    if args.worker:
        path_run.collect(args.directory, sys.modules[__name__])
    else:
        isolated.check_host()
        isolated.check_free()
        if args.directory.exists() or not args.directory.parent.is_dir():
            raise ValueError('expected fresh archive path')
        argv = path_run.command(args.directory)
        argv[argv.index(str(Path(path_run.__file__).resolve()))] = str(Path(__file__).resolve())
        print(json.dumps(argv))
