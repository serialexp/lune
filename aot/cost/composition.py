"""Fixed opcode stream, different paths through it. No candidate or holdout data."""
import argparse
from dataclasses import asdict, dataclass
from itertools import combinations, product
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

NAME = 'composition-v1'
ASSEMBLY = 'composition.S'
SOURCES = ('composition.py',)
STREAM = 'AM'*8
OPS = {'A': 'vpaddd', 'M': 'vpmulld'}
# Frozen before acquisition: rounded register costs and depth-zero baselines
# from vector-depth-v1. A paired tie uses the existing [0.97, 1.03] band.
PARENT = 'b8442145f6eb327de476f282458a8965e9098a677938012e1017e4716d98025d'


@dataclass(frozen=True)
class Case:
    offset: int
    chain: str
    branch: bool


def predict(c):
    return (21 if c.branch else 17) + sum({'A': 2, 'M': 3}[op] for op in c.chain)


def contrasts():
    yield 'equal', 'AAAAAA', 'MMMM'
    for positions in combinations(range(5), 2):
        yield 'equal', 'AAAAAA', ''.join('M' if i in positions else 'A' for i in range(5))
    yield 'order', 'AAAMM', 'MMAAA'
    for n in (4, 5, 6):
        yield 'same-depth', 'A'*n, 'M'*n
    yield 'mixed-length', 'AMAM', 'AMAMAMAM'


def pairs():
    for offset, branch in product((0, 16, 32, 48), (True, False)):
        for contrast, a, b in contrasts():
            yield contrast, Case(offset, a, branch), Case(offset, b, branch)


def cases():
    for _, a, b in pairs():
        yield a
        yield b


def body(c):
    ops = ['mov ecx,r10d', 'mov BYTE PTR [rdi+0x2],cl', 'vmovq xmm0,QWORD PTR [rdi+0x2]']
    # Earliest embedding: solve only the register dependencies, never move
    # an opcode. All filler reads loop invariants and has no true consumers.
    used = 0
    for op in STREAM:
        if used < len(c.chain) and op == c.chain[used]:
            src = 'xmm1' if used else 'xmm0'
            ops.append(f'{OPS[op]} xmm1,{src},xmm7')
            used += 1
        else:
            ops.append(f'{OPS[op]} xmm2,xmm3,xmm7')
    if not used or used != len(c.chain):
        raise ValueError('path not embedded in opcode stream')
    return ops + ['vptest xmm1,xmm1', 'je reject' if c.branch else '66 90',
                  'movbe eax,DWORD PTR [rdi+0x2]']


def assembly(entries):
    yield '.file "composition.S"\n.intel_syntax noprefix\n.text'
    for i, c in enumerate(entries):
        yield f'.balign 64\nprobe{i}:\nmov r10,rdx\nvmovq xmm3,[rdi+256]\nvmovdqa xmm7,[rip+three]'
        yield f'.balign 64\n.fill {c.offset},1,0x90\nloop{i}:'
        for op in body(c):
            if op.startswith(('vpaddd ', 'vpmulld ')):
                yield '{vex3} '+op
            elif op == '66 90':
                yield '.byte 0x66,0x90'
            else:
                yield op+str(i) if op == 'je reject' else op
        yield f'dec r10\njnz loop{i}\nend{i}:\nmov [rsi],rax\nvmovdqu [rdi+512],xmm1'
        yield f'vzeroupper\nret\nreject{i}:\nud2'
    yield '.section .rodata\n.balign 64\nthree: .long 3,3,3,3'
    yield '.global probes,probe_count\nprobes:'
    for i in range(len(entries)):
        yield f'.quad probe{i}'
    yield f'probe_count: .quad {len(entries)}\n.section .note.GNU-stack,"",@progbits'


def reference(c, n):
    # The final trip writes counter byte 1, independent of the trip count.
    page = interactions.initial()
    page[2] = 1
    state = [0x1020304050607081+2*k for k in range(9)]
    state[0] = int.from_bytes(page[2:6], 'big')
    scale, bias = 1, 0
    for op in c.chain:
        if op == 'A':
            bias += 3
        else:
            scale *= 3
            bias *= 3
    words = struct.unpack('<4I', page[2:10]+bytes(8))
    struct.pack_into('<4I', page, 512, *((x*scale+bias) & 0xffffffff for x in words))
    return struct.pack('<9Q', *state)+page


def inspect(text, entries):
    labels = {name: int(addr, 16) for addr, name in re.findall(r'^([0-9a-f]+) <(\w+)>:', text, re.M)}
    code = {}
    for line in text.splitlines():
        fields = line.split('\t')
        if len(fields) == 3 and fields[0].strip().endswith(':'):
            code[int(fields[0].strip()[:-1], 16)] = bytes.fromhex(fields[1]), ' '.join(fields[2].split())
    rows = []
    boundaries = None
    for i, c in enumerate(entries):
        pc = start = labels[f'loop{i}']
        ops = body(c) + ['dec r10', f'jne {start:x} <loop{i}>']
        sizes = []
        for expected in ops:
            raw, actual = code[pc]
            sizes.append(len(raw))
            pc += len(raw)
            if expected.startswith(('vpaddd ', 'vpmulld ')) and (len(raw) != 5 or raw[0] != 0xc4):
                raise ValueError('expected five-byte VEX3 form')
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
        if boundaries is None:
            boundaries = sizes
        if sizes != boundaries:
            raise ValueError('unmatched instruction boundaries')
        rows.append(dict(**asdict(c), prediction=predict(c), entry=labels[f'probe{i}'], address=start,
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
