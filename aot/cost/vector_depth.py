"""Compare dependent vector depth with separately timed register recurrences."""
import argparse
from dataclasses import asdict, dataclass, replace
from itertools import product
import json
from pathlib import Path
import re
import struct
import subprocess
import sys

import depth
import interactions
import isolated
import path_run
import probes
from qualify import FLAGS, HERE, trial

NAME = 'vector-depth-v1'
ASSEMBLY = 'vector_depth.S'
SOURCES = ('vector_depth.py', 'depth.py')
OPS = ('vpaddd', 'vpxor', 'vpshufb', 'vpmulld')


@dataclass(frozen=True)
class Case:
    offset: int
    op: str
    depth: int
    branch: bool = True
    dependent: bool = True
    serial: bool = False


def pairs():
    for offset, op in product((0, 16, 32, 48), OPS):
        for d in depth.DEPTHS:
            a = Case(offset, op, d)
            yield 'branch', a, replace(a, branch=False)
        a = Case(offset, op, 16)
        yield 'source', a, replace(a, dependent=False)
        # The accumulator crosses the backedge. Compare unroll factors to
        # check whether loop overhead biases the per-operation estimate.
        a = Case(offset, op, 16, False, False, True)
        yield 'serial', a, replace(a, depth=32)


def cases():
    for _, a, b in pairs():
        yield a
        yield b


def body(c):
    if c.op not in OPS or c.depth not in ((16, 32) if c.serial else depth.DEPTHS):
        raise ValueError('unsupported vector shape')
    if c.serial:
        if c.dependent or c.branch:
            raise ValueError('unexpected serial control')
        return [f'{c.op} xmm1,xmm1,xmm7']*c.depth
    if not c.dependent and (not c.branch or c.depth != 16):
        raise ValueError('unexpected independent control')
    ops = ['mov ecx,r10d', 'mov BYTE PTR [rdi+0x2],cl', 'vmovq xmm0,QWORD PTR [rdi+0x2]']
    src = 'xmm0' if c.dependent else 'xmm3'
    for i in range(16):
        if i < c.depth:
            ops.append(f'{c.op} xmm1,{src},xmm7')
            src = 'xmm1'
        else:
            ops.append(f'{c.op} xmm2,xmm3,xmm7')
    return ops + [f'vptest {src},{src}', 'je reject' if c.branch else '66 90',
                  'movbe eax,DWORD PTR [rdi+0x2]']


def assembly(entries):
    yield '.file "vector_depth.S"\n.intel_syntax noprefix\n.text'
    for i, c in enumerate(entries):
        const = 'mask' if c.op == 'vpshufb' else 'three'
        yield f'.balign 64\nprobe{i}:\nmov r10,rdx\nvmovq xmm3,[rdi+256]\nvmovdqa xmm7,[rip+{const}]'
        yield f'vmovdqa xmm1,xmm3\n.balign 64\n.fill {c.offset},1,0x90\nloop{i}:'
        for op in body(c):
            if op.startswith(c.op+' '):
                yield '{vex3} '+op
            elif op == '66 90':
                yield '.byte 0x66,0x90'
            else:
                yield op+str(i) if op == 'je reject' else op
        yield f'dec r10\njnz loop{i}\nend{i}:'
        if not c.serial:
            yield 'mov [rsi],rax'
        result = 'xmm1' if c.depth else 'xmm0'
        yield f'vmovdqu [rdi+512],{result}\nvzeroupper\nret\nreject{i}:\nud2'
    yield '.section .rodata\n.balign 64\nthree: .long 3,3,3,3\nmask:'
    yield '.byte '+','.join(str((i+1)%8 + (i//8)*8) for i in range(16))
    yield '.global probes,probe_count\nprobes:'
    for i in range(len(entries)):
        yield f'.quad probe{i}'
    yield f'probe_count: .quad {len(entries)}\n.section .note.GNU-stack,"",@progbits'


def apply(op, data, count):
    if op == 'vpshufb':
        k = count%8
        return data[k:8]+data[:k]+data[8+k:]+data[8:8+k]
    words = struct.unpack('<4I', data)
    if op == 'vpmulld':
        factor = pow(3, count, 1 << 32)
        words = [x*factor for x in words]
    elif op == 'vpaddd':
        words = [x+3*count for x in words]
    elif op == 'vpxor':
        words = [x ^ (3 if count%2 else 0) for x in words]
    else:
        raise ValueError('unknown operation')
    return struct.pack('<4I', *(x & 0xffffffff for x in words))


def reference(c, n):
    page = interactions.initial()
    state = [0x1020304050607081+2*k for k in range(9)]
    if not c.serial:
        page[2] = 1
        state[0] = int.from_bytes(page[2:6], 'big')
    start = 2 if c.dependent else 256
    data = page[start:start+8]+bytes(8)
    page[512:528] = apply(c.op, data, c.depth*(n if c.serial else 1))
    return struct.pack('<9Q', *state)+page


def inspect(text, entries):
    labels = {name: int(addr, 16) for addr, name in re.findall(r'^([0-9a-f]+) <(\w+)>:', text, re.M)}
    code = {}
    for line in text.splitlines():
        fields = line.split('\t')
        if len(fields) == 3 and fields[0].strip().endswith(':'):
            code[int(fields[0].strip()[:-1], 16)] = bytes.fromhex(fields[1]), ' '.join(fields[2].split())
    rows = []
    boundaries = {}
    for i, c in enumerate(entries):
        pc = start = labels[f'loop{i}']
        ops = body(c) + ['dec r10', f'jne {start:x} <loop{i}>']
        sizes = []
        for expected in ops:
            raw, actual = code[pc]
            sizes.append(len(raw))
            pc += len(raw)
            if expected.startswith(c.op+' ') and (len(raw) != 5 or raw[0] != 0xc4):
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
        if sizes != boundaries.setdefault(c.depth if c.serial else 0, sizes):
            raise ValueError('unmatched instruction boundaries')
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
