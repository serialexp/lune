"""Fixed-work vector depth, independent-source and branch controls."""
import argparse
from dataclasses import asdict, dataclass, replace
from itertools import product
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

NAME = 'depth-v1'
ASSEMBLY = 'depth.S'
SOURCES = ('depth.py',)
DEPTHS = (0, 1, 2, 4, 8, 16)


@dataclass(frozen=True)
class Case:
    offset: int
    depth: int
    overlap: bool
    branch: bool
    dependent: bool = True


def pairs():
    for offset, depth in product((0, 16, 32, 48), DEPTHS):
        for overlap, branch in product((True, False), repeat=2):
            a = Case(offset, depth, overlap, branch)
            yield 'source', a, replace(a, dependent=False)
        a = Case(offset, depth, True, True)
        yield 'branch', a, replace(a, branch=False)


def cases():
    for _, a, b in pairs():
        yield a
        yield b


def body(c):
    if c.depth not in DEPTHS:
        raise ValueError('unsupported shuffle depth')
    ops = ['mov ecx,r10d', f'mov BYTE PTR [rdi+{2 if c.overlap else 66:#x}],cl',
           'vmovq xmm0,QWORD PTR [rdi+0x2]']
    # Every filler reads only loop invariants, never a prior destination.
    # Put the chain first to keep its distance from the load constant.
    src = 'xmm0' if c.dependent else 'xmm3'
    for i in range(16):
        if i < c.depth:
            ops.append(f'vpshufb xmm1,{src},xmm7')
            src = 'xmm1'
        else:
            ops.append('vpshufb xmm2,xmm3,xmm7')
    # A qword with nonzero invariant neighbours stays nonzero under the
    # permutation. Keep the test even when the branch is replaced by a NOP.
    ops += [f'vptest {src},{src}', 'je reject' if c.branch else '66 90',
            'movbe eax,DWORD PTR [rdi+0x2]']
    return ops


def assembly(entries):
    yield '.file "depth.S"\n.intel_syntax noprefix\n.text'
    for i, c in enumerate(entries):
        yield f'.balign 64\nprobe{i}:\nmov r10,rdx\nvmovq xmm3,[rdi+256]\nvmovdqa xmm7,[rip+mask]'
        yield f'.balign 64\n.fill {c.offset},1,0x90\nloop{i}:'
        for op in body(c):
            if op == '66 90':
                yield '.byte 0x66,0x90'
            else:
                yield op+str(i) if op == 'je reject' else op
        yield f'dec r10\njnz loop{i}\nend{i}:\nmov [rsi],rax'
        result = 'xmm1' if c.depth else ('xmm0' if c.dependent else 'xmm3')
        yield f'vmovdqu [rdi+512],{result}\nvzeroupper\nret\nreject{i}:\nud2'
    yield '.section .rodata\n.balign 64\nmask:'
    yield '.byte '+','.join(str((i+1)%8 + (i//8)*8) for i in range(16))
    yield '.global probes,probe_count\nprobes:'
    for i in range(len(entries)):
        yield f'.quad probe{i}'
    yield f'probe_count: .quad {len(entries)}\n.section .note.GNU-stack,"",@progbits'


def reference(c, n):
    page = interactions.initial()
    page[2 if c.overlap else 66] = 1
    start = 2 if c.dependent else 256
    qword = page[start:start+8]
    shift = c.depth % 8
    page[512:528] = qword[shift:]+qword[:shift]+bytes(8)
    state = [0x1020304050607081+2*k for k in range(9)]
    state[0] = int.from_bytes(page[2:6], 'big')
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
            if expected == '66 90':
                if raw != bytes.fromhex(expected):
                    raise ValueError('wrong padding instruction')
                continue
            if expected == 'je reject':
                expected = f"je {labels[f'reject{i}']:x} <reject{i}>"
            if actual != expected:
                raise ValueError(f'{i}: {actual} != {expected}')
        if start%64 != c.offset or pc != labels[f'end{i}']:
            raise ValueError('wrong loop extent or placement')
        if previous is not None and sizes != previous:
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
    text = text[text.index('Disassembly of section'):]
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
