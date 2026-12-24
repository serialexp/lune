"""Standalone public mixed-path probes. Do not change the frozen P1 images."""
from itertools import product
import re
import struct
import subprocess

import interactions
import probes
from qualify import FLAGS, HERE, trial

MOD = 1_000_000_007
MAGIC = 18_446_743_945
REDUCE = ('imul rax,QWORD PTR [rip+magic]', 'mul QWORD PTR [rip+modulus]')
CHAINS = {
    'product': ('add rax,QWORD PTR [r8]', *REDUCE),
    'divide': ('add rax,QWORD PTR [r8]', 'xor edx,edx', 'div QWORD PTR [rip+modulus]'),
    'conditional': (*REDUCE, 'add rdx,QWORD PTR [r8]', 'mov rax,rdx',
                    f'sub rdx,{MOD:#x}', 'cmovb rdx,rax'),
}
WIDTHS = {4: 'movbe eax,DWORD', 8: 'vmovq xmm0,QWORD', 16: 'vmovdqu xmm0,XMMWORD',
          32: 'vmovdqu ymm0,YMMWORD'}


def cases():
    # Compare the identical reduction with and without the memory recurrence.
    # For the byte controls move only the store, keeping the load address fixed.
    for offset in (0, 16, 32, 48):
        for kind in CHAINS:
            for linked in (True, False):
                yield kind, offset, 0, linked
        for width, linked in product((4, 8, 16, 32, 36), (True, False)):
            yield 'byte', offset, width, linked


def body(kind, width, linked):
    if kind in CHAINS:
        dest = 'r8' if linked else 'r9'
        return ['movzx eax,r10b', 'bswap eax', *CHAINS[kind], f'mov QWORD PTR [{dest}],rdx']
    if kind != 'byte' or width not in (*WIDTHS, 36):
        raise ValueError('unknown mixed case')
    # Both store displacements are disp8. 36 means two reads, not a 36-byte load.
    ops = ['mov ecx,r10d', f'mov BYTE PTR [rdi+{2 if linked else 66:#x}],cl']
    for w in ((32, 4) if width == 36 else (width,)):
        ops.append(f'{WIDTHS[w]} PTR [rdi+0x2]')
    return ops


def assembly(entries):
    yield '.file "mixed.S"\n.intel_syntax noprefix\n.text'
    for i, (kind, offset, width, linked) in enumerate(entries):
        yield f'.balign 64\nprobe{i}:\nmov r10,rdx'
        if kind in CHAINS:
            yield 'lea r8,[rdi+512]\nlea r9,[rdi+640]\nmov QWORD PTR [r8],0'
        yield f'.balign 64\n.fill {offset},1,0x90\nloop{i}:'
        yield from body(kind, width, linked)
        yield f'dec r10\njnz loop{i}\nend{i}:'
        if width in (4, 36):
            yield 'mov [rsi],rax'
        if width >= 8:
            yield 'vmovdqu [rdi+1024],ymm0\nvzeroupper'
        yield 'ret'
    yield f'.section .rodata\n.balign 64\nmagic: .quad {MAGIC}\nmodulus: .quad {MOD}'
    yield '.global probes,probe_count\nprobes:'
    for i in range(len(entries)):
        yield f'.quad probe{i}'
    yield f'probe_count: .quad {len(entries)}\n.section .note.GNU-stack,"",@progbits'


def reference(entry, n):
    kind, _, width, linked = entry
    page = bytearray(interactions.initial())
    state = [0x1020304050607081+2*k for k in range(9)]
    if kind in CHAINS:
        struct.pack_into('<Q', page, 512, 0)
        full, tail = divmod(n, 256)
        total = full*32640 + tail*(tail+1)//2 if linked else 1
        struct.pack_into('<Q', page, 512 if linked else 640, (total << 24) % MOD)
    else:
        page[2 if linked else 66] = 1
        if width in (4, 36):
            state[0] = int.from_bytes(page[2:6], 'big')
        if width >= 8:
            page[1024:1056] = page[2:2+min(width, 32)].ljust(32, b'\0')
    return struct.pack('<9Q', *state) + page


def inspect(text, entries):
    labels = {name: int(pc, 16) for pc, name in re.findall(r'^([0-9a-f]+) <(\w+)>:', text, re.M)}
    code = {}
    for line in text.splitlines():
        fields = line.split('\t')
        if len(fields) == 3 and fields[0].strip().endswith(':'):
            code[int(fields[0].strip()[:-1], 16)] = bytes.fromhex(fields[1]), ' '.join(fields[2].split())
    rows = []
    for i, (kind, offset, width, linked) in enumerate(entries):
        pc = start = labels[f'loop{i}']
        ops = body(kind, width, linked) + ['dec r10', f'jne {start:x} <loop{i}>']
        for expected in ops:
            raw, actual = code[pc]
            pc += len(raw)
            for symbol in ('magic', 'modulus'):
                if symbol in expected:
                    target = labels[symbol]
                    expected = expected.replace(symbol, hex(target-pc)) + f' # {target:x} <{symbol}>'
            if actual != expected:
                raise ValueError(f'{i}: {actual} != {expected}')
        if start%64 != offset or pc != labels[f'end{i}']:
            raise ValueError('wrong placement or extent')
        rows.append(dict(kind=kind, offset=offset, width=width, linked=linked, address=start,
                         entry=labels[f'probe{i}'], instructions=len(ops)))
    return rows


def build(root):
    entries = list(cases())
    asm, exe = root/'mixed.S', root/'probes'
    asm.write_text('\n'.join(assembly(entries))+'\n')
    flags = [*FLAGS, '-DTIMED', '-DINTERACTIONS', f'-DEXPECTED_COUNT={len(entries)}']
    subprocess.run([trial.GCC, *flags, HERE/'probe_driver.c', asm, '-o', exe], check=True)
    text = subprocess.check_output(['objdump', '-dw', '-Mintel', exe], text=True)
    text = text[text.index('Disassembly of section'):]
    symbols = subprocess.check_output(['nm', '-n', exe], text=True)
    for name in ('magic', 'modulus'):
        addr, = re.findall(rf'^([0-9a-f]+) r {name}$', symbols, re.M)
        text += f'\n{addr} <{name}>:\n'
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
