"""Linked image checks and acquisition entry for fixed-layout binary vector paths."""
import argparse
from dataclasses import asdict
import json
from pathlib import Path
import re
import subprocess

import isolated
import path_run
import probes
from qualify import FLAGS, HERE, trial


def assembly(entries, body):
    yield '.file "vector_image.S"\n.intel_syntax noprefix\n.text'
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


def inspect(text, entries, body, predict):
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
        rows.append(dict(asdict(c), slots=list(c.slots), prediction=predict(c), entry=labels[f'probe{i}'], address=start,
                         size=pc-start, instructions=len(ops)))
    return rows


def build(root, image):
    entries = list(image.cases())
    asm, exe = root/image.ASSEMBLY, root/'probes'
    asm.write_text('\n'.join(assembly(entries, image.body))+'\n')
    flags = [*FLAGS, '-DTIMED', '-DINTERACTIONS', f'-DEXPECTED_COUNT={len(entries)}']
    subprocess.run([trial.GCC, *flags, HERE/'probe_driver.c', asm, '-o', exe], check=True)
    text = subprocess.check_output(['objdump', '-dw', '-Mintel', exe], text=True)
    text = text[text.index('Disassembly of section'):]
    (root/'linked.txt').write_text(text)
    rows = image.inspect(text, entries)
    output = subprocess.check_output([exe], timeout=10)
    pos = probes.check_dispatch(text, output, len(entries))
    for i, entry in enumerate(entries):
        for count in probes.COUNTS:
            data = image.reference(entry, count)
            if output[pos:pos+len(data)] != data:
                raise ValueError(f'wrong output for {i} at {count}')
            pos += len(data)
    if pos != len(output):
        raise ValueError('trailing output')
    return rows, flags


def main(image):
    parser = argparse.ArgumentParser(description=image.__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--worker', action='store_true')
    args = parser.parse_args()
    if args.worker:
        path_run.collect(args.directory, image)
    else:
        isolated.check_host()
        isolated.check_free()
        if args.directory.exists() or not args.directory.parent.is_dir():
            raise ValueError('expected fresh archive path')
        argv = path_run.command(args.directory)
        argv[argv.index(str(Path(path_run.__file__).resolve()))] = str(Path(image.__file__).resolve())
        print(json.dumps(argv))
