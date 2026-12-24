"""Trusted full-loop replicas for public SmallArray diagnostics, never archived executables."""
from itertools import combinations
from dataclasses import asdict
from functools import lru_cache
import json
import re
import struct
import subprocess
import sys
from importlib.util import module_from_spec, spec_from_file_location

import interactions
import probes
from qualify import FLAGS, HERE, trial
import smallarray
import vector_image

spec = spec_from_file_location('bounds_search', HERE.parent/'bounds/search.py')
search = module_from_spec(spec)
spec.loader.exec_module(search)

NAME = 'roundtrip-v1'
ASSEMBLY = 'roundtrip.S'
SOURCES = ('roundtrip.py', 'roundtrip_model.py', '../bounds/search.py', 'smallarray.py', 'dependencies.py', 'corpus.json')
SYNTH = 'synthesis-claude-01'
ROOT = HERE.parents[2]/'codec-trial-runs'
RECORDS = {k: v for k, v in json.loads((HERE/'corpus.json').read_text())['candidates'].items()
           if k.startswith('bounds-v1/') or k == SYNTH}
NAMES = sorted(RECORDS)


def pairs():
    return combinations(NAMES, 2)


def cases():
    for pair in pairs():
        yield from pair


def graphs(root=ROOT):
    return {k: smallarray.trace(root/'p0-v1'/k/'linked.txt', RECORDS[k]) for k in NAMES}


def instructions(name):
    if name == SYNTH:
        # Independent transcription of the audited 34-op success path. No
        # participant source or bytes from disk are assembled or executed.
        return '''movq 3(%rdi),%rax
movb %cl,2(%rdi)
vmovdqu 10(%rdi),%ymm1
vmovdqa .Lswap(%rip),%ymm2
shlq $8,%rax
movb %cl,%al
vmovq %rax,%xmm0
vpshufb %ymm2,%ymm1,%ymm4
vpshufb %xmm2,%xmm0,%xmm3
bswapl %eax
vmovdqu %ymm4,8(%rsi)
vmovq %xmm3,(%rsi)
vpshufb %ymm2,%ymm4,%ymm6
vpshufb %xmm2,%xmm3,%xmm5
movw $0xa00,(%rdx)
vmovdqu %ymm6,10(%rdx)
vmovq %xmm5,2(%rdx)
imulq .Lmagic(%rip),%rax
mulq .Lmod(%rip)
vpxor %ymm1,%ymm6,%ymm6
vpxor %xmm0,%xmm5,%xmm5
vpor %ymm5,%ymm6,%ymm6
addq (%r8),%rdx
movq %rdx,%rax
subq $1000000007,%rax
cmovbq %rdx,%rax
cmpw $0xa00,(%rdi)
jne .Lreject
vptest %ymm6,%ymm6
jne .Lreject
movq %rax,(%r8)
movl $1,%eax
vzeroupper
ret'''.splitlines()
    key = name.removeprefix('bounds-v1/')
    first, last = map(int, key.split('-')[0].split('+')) if '+' in key else (8, 32)
    rebuild = key.startswith('early') or key in ('register', 'rebuilt')
    reduction = ('divide' if key == 'div' or key.endswith('-divide') else
                 'early' if rebuild and key != 'rebuilt' else 'direct')
    return list(search.body(((0, first), (40-last, last)), 'reg' if key == 'register' else 'mem',
                            reduction, 'clean' in key, 'rebuild' if rebuild else 'byte'))


def assembly():
    yield '''.section .rodata
.balign 64
swapmask:
.Lswap: .byte 3,2,1,0,7,6,5,4,11,10,9,8,15,14,13,12
.byte 3,2,1,0,7,6,5,4,11,10,9,8,15,14,13,12
.Lmagic: .quad 18446743945
.Lmod: .quad 1000000007
.text'''
    for i, name in enumerate(NAMES):
        yield f'''.balign 64
probe{i}:
push %rbx
push %r12
push %r13
push %r14
push %r15
mov %edx,%ebx
mov %rdi,%r13
lea 256(%rdi),%r12
lea 512(%rdi),%r14
lea 768(%rdi),%r15
movq $0,(%r15)
movw $0xa00,(%r13)'''
        for j in range(10):
            yield f'movl ${(j+1)<<24},{2+4*j}(%r13)\nmovl ${j+1},{4*j}(%r12)\nmovl $0,{2+4*j}(%r14)'
        yield f'''movw $0,(%r14)
.balign 64
.fill 8,1,0x90
loop{i}:
mov %r15,%r8
mov %ebx,%ecx
mov %r14,%rdx
mov %r12,%rsi
mov %r13,%rdi
call body{i}
check{i}:
cmp $1,%eax
jne failure{i}
sub $1,%ebx
jne loop{i}
vzeroupper
pop %r15
pop %r14
pop %r13
pop %r12
pop %rbx
ret
.balign 64
.fill 33,1,0x90
reject{i}: ud2
.balign 64
body{i}:'''
        for op in instructions(name):
            yield op.replace('.Lreject', f'reject{i}' if name != SYNTH else f'failure{i}')
        yield f'failure{i}: ud2'
    yield '.section .rodata\n.balign 64\n.global probes,probe_count\nprobes:'
    for name in cases():
        yield f'.quad probe{NAMES.index(name)}'
    yield f'probe_count: .quad {len(list(cases()))}\n.section .note.GNU-stack,"",@progbits'


@lru_cache(maxsize=64)
def reference(name, n):
    page = interactions.initial()
    words = [(1 << 24)+1, *range(2, 11)]
    page[:42] = page[512:554] = struct.pack('>H10I', 10, *words)
    struct.pack_into('<10I', page, 256, *words)
    blocks, tail = divmod(n, 256)
    high = blocks*32640 + tail*(tail+1)//2
    struct.pack_into('<Q', page, 768, (n+(high << 24)) % 1_000_000_007)
    return struct.pack('<9Q', *(0x1020304050607081+2*k for k in range(9)))+page


def signature(op, base):
    text = op['text']
    if text.startswith(('call ', 'jne ')):
        text = text.split()[0]
    if 'rip+' in text:
        addr, = [x['start'] for x in op['reads'] if x['space'] == 'constants']
        text = re.sub(r'rip\+0x[0-9a-f]+', f'const+{addr-base}', text)
    return text, len(op['encoding'])


def inspect(text, entries):
    labels = {name: int(pc, 16) for pc, name in re.findall(r'^([0-9a-f]+) <(\w+)>:', text, re.M)}
    base = labels['swapmask']
    data = {int(addr, 16): bytes.fromhex(values) for addr, values in re.findall(
        r'^ ([0-9a-f]+) ((?:[0-9a-f]{8} ){4})', text, re.M)}
    if (base%64 or b''.join(data[base+i] for i in (0, 16, 32)) !=
            bytes(i^3 for i in range(16))*2 + struct.pack('<QQ', 18446743945, 1000000007)):
        raise ValueError('constant drift')
    pinned = graphs()
    rows = {}
    for i, name in enumerate(NAMES):
        loop, body, check = (labels[f'{key}{i}'] for key in ('loop', 'body', 'check'))
        ops = (list(smallarray.block(text, loop, 'call')) + list(smallarray.block(text, body, 'ret')) +
               list(smallarray.block(text, check, 'sub')) + list(smallarray.block(text, check+12, 'jne')))
        targets = [int(o.text.split()[1], 16) for o in ops if o.text.startswith(('call ', 'jne '))]
        fail = labels[f'failure{i}']
        reject = fail if name == SYNTH else labels[f'reject{i}']
        if targets != [body, reject, reject, fail, loop] or loop%64 != 8 or body%64:
            raise ValueError('caller or branch target drift')
        actual = [signature(asdict(o), labels['swapmask']) for o in ops]
        expected = [signature(o, 0x488800) for o in pinned[name]['operations']]
        if actual != expected:
            raise ValueError(f'{name}: success path drift')
        rows[name] = dict(name=name, instructions=len(ops), entry=labels[f'probe{i}'], body=body, address=loop)
    return [rows[name] for name in entries]


def build(root):
    asm, exe = root/ASSEMBLY, root/'probes'
    asm.write_text('\n'.join(assembly())+'\n')
    entries = list(cases())
    flags = [*FLAGS, '-DTIMED', '-DINTERACTIONS', f'-DEXPECTED_COUNT={len(entries)}']
    subprocess.run([trial.GCC, *flags, HERE/'probe_driver.c', asm, '-o', exe], check=True)
    text = subprocess.check_output(['objdump', '-d', '-Mintel', exe], text=True)
    text += subprocess.check_output(['objdump', '-s', '-j', '.rodata', exe], text=True)
    text += next(line.split()[0] for line in subprocess.check_output(['nm', exe], text=True).splitlines()
                 if line.endswith(' swapmask'))+' <swapmask>:\n'
    text = text[text.index('Disassembly of section'):]
    (root/'linked.txt').write_text(text)
    rows = inspect(text, entries)
    output = subprocess.check_output([exe], timeout=10)
    pos = 8*len(rows)
    if struct.unpack_from(f'<{len(rows)}Q', output) != tuple(row['entry'] for row in rows):
        raise ValueError('dispatch drift')
    for name in entries:
        for count in probes.COUNTS:
            data = reference(name, count)
            if output[pos:pos+len(data)] != data:
                raise ValueError(f'wrong output for {name} at {count}')
            pos += len(data)
    if pos != len(output):
        raise ValueError('trailing output')
    return rows, flags


if __name__ == '__main__':
    vector_image.main(sys.modules[__name__])
