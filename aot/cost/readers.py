"""Two wider readers of a byte store. Synthetic controls and a packed shuffle path."""
from dataclasses import asdict, dataclass, replace
import re
import struct
import subprocess

import interactions
import mixed_probes
import probes
from qualify import FLAGS, HERE, trial


NAME = 'readers-v1'
ASSEMBLY = 'readers.S'
SOURCES = ('mixed_probes.py', 'readers.py')


@dataclass(frozen=True)
class Case:
    offset: int
    width: int
    work: str
    overlap: bool = True
    late: bool = True
    delay: str = 'none'


def pairs():
    for offset in (0, 16, 32, 48):
        for width in (8, 16, 32):
            for work, late in [('empty', False), ('adds', True), ('shuffle', True), ('shuffle', False)]:
                a = Case(offset, width, work, late=late)
                yield 'overlap', a, replace(a, overlap=False)
        for delay in ('ready', 'data', 'store', 'second'):
            a = Case(offset, 8, 'shuffle', delay=delay)
            yield 'overlap', a, replace(a, overlap=False)
        for delay in ('data', 'store', 'second'):
            for overlap in (True, False):
                a = Case(offset, 8, 'shuffle', overlap, delay=delay)
                yield 'readiness', a, replace(a, delay='ready')
        for overlap in (True, False):
            a = Case(offset, 16, 'shuffle', overlap)
            yield 'spacing', a, replace(a, late=False)
        # Direct paired order contrast. Keep work, including all stores, fixed.
        for width in (8, 32):
            for work in ('adds', 'shuffle'):
                for overlap in (True, False):
                    a = Case(offset, width, work, overlap)
                    yield 'spacing', a, replace(a, late=False)


def cases():
    for _, a, b in pairs():
        yield a
        yield b


def shuffle(width):
    # Mirror the packed 8+32, 16+32 and 32+8 paths. Use disjoint slots
    # inside one guarded mapping and a RIP-relative per-dword byte swap.
    for i, (size, start) in enumerate(((width, 0), (8, 32) if width == 32 else (32, 8))):
        v = 'ymm' if size == 32 else 'xmm'
        mask = 'YMMWORD' if size == 32 else 'XMMWORD'
        move, target = mixed_probes.WIDTHS[size].split(',')
        if i:
            yield f'{move},{target} PTR [rdi+{start+2:#x}]'
        for lane, base in enumerate((512, 1026)):
            yield f'vpshufb {v}1,{v}{lane},{mask} PTR [rip+swapmask]'
            yield f'{move.split()[0]} {target} PTR [rdi+{base+start:#x}],{v}1'
        yield f'vpxor {v}{2-i},{v}1,{v}0'
    yield from ('vpor ymm2,ymm2,ymm1', 'mov WORD PTR [rdi+0x400],0xa00',
                'cmp WORD PTR [rdi],0xa00', 'jne reject', 'vptest ymm2,ymm2', 'jne reject')


def body(c):
    if c.width not in (8, 16, 32) or c.delay not in ('none', 'ready', 'data', 'store', 'second'):
        raise ValueError('invalid read configuration')
    if c.delay != 'none' and (c.work != 'shuffle' or not c.late or c.width != 8):
        raise ValueError('unsupported readiness combination')
    ops = ['mov ecx,r10d']
    store = load = 'rdi'
    data = 'cl'
    if c.delay != 'none':
        # r8 is zero via an actual dependency, r9 is ready zero. Same
        # arithmetic, addressing modes and instruction lengths in all arms.
        ops += ['mov r8,r10', *(['imul r8,r11']*4), 'sub r8,r10', 'and r8,0x7',
                'lea rdx,[rcx+r8*1]' if c.delay == 'data' else 'lea rdx,[rcx+r9*1]']
        data = 'dl'
        store += '+r8*1' if c.delay == 'store' else '+r9*1'
        load += '+r8*1' if c.delay == 'second' else '+r9*1'
    ops += [f'mov BYTE PTR [{store}+{2 if c.overlap else 66:#x}],{data}',
            f'{mixed_probes.WIDTHS[c.width]} PTR [rdi+0x2]']
    if c.work == 'shuffle':
        middle = list(shuffle(c.width))
    elif c.work == 'adds':
        middle = [f'add {reg},rcx' for reg in ('r8', 'r9', 'rdx', 'r11')*4 + ('r8',)]
    elif c.work == 'empty':
        middle = []
    else:
        raise ValueError('unknown intervening work')
    second = [f'movbe eax,DWORD PTR [{load}+0x2]']
    return ops + (middle + second if c.late else second + middle)


def assembly(entries):
    yield '.file "readers.S"\n.intel_syntax noprefix\n.text'
    for i, c in enumerate(entries):
        yield f'.balign 64\nprobe{i}:\nmov r10,rdx\nmov WORD PTR [rdi],0xa00'
        yield 'xor r8d,r8d\nxor r9d,r9d\nxor edx,edx\nmov r11d,3'
        yield f'.balign 64\n.fill {c.offset},1,0x90\nloop{i}:'
        for op in body(c):
            yield op+str(i) if op == 'jne reject' else op
        yield f'dec r10\njnz loop{i}\nend{i}:\nmov [rsi],rax'
        if c.work == 'adds':
            for j, reg in enumerate(('r8', 'r9', 'rdx', 'r11')):
                yield f'mov [rsi+{8*(j+1)}],{reg}'
        if c.work != 'shuffle':
            yield 'vmovdqu [rdi+1536],ymm0'
        yield f'vzeroupper\nret\nreject{i}:\nud2'
    yield '.section .rodata\n.balign 64\nswapmask:'
    yield '.byte 3,2,1,0,7,6,5,4,11,10,9,8,15,14,13,12,3,2,1,0,7,6,5,4,11,10,9,8,15,14,13,12'
    yield '.global probes,probe_count\nprobes:'
    for i in range(len(entries)):
        yield f'.quad probe{i}'
    yield f'probe_count: .quad {len(entries)}\n.section .note.GNU-stack,"",@progbits'


def reference(c, n):
    page = interactions.initial()
    page[:2] = b'\0\x0a'
    page[2 if c.overlap else 66] = 1
    state = [0x1020304050607081+2*k for k in range(9)]
    state[0] = int.from_bytes(page[2:6], 'big')
    if c.work == 'shuffle':
        page[1024:1066] = page[:42]
        for i in range(0, 40, 4):
            page[512+i:516+i] = page[2+i:6+i][::-1]
    else:
        page[1536:1568] = page[2:2+c.width].ljust(32, b'\0')
        if c.work == 'adds':
            total = n*(n+1)//2
            state[1:5] = [5*total, 4*total, 4*total, 3+4*total]
    return struct.pack('<9Q', *state)+page


def inspect(text, entries):
    labels = {name: int(addr, 16) for addr, name in re.findall(r'^([0-9a-f]+) <(\w+)>:', text, re.M)}
    code = {}
    for line in text.splitlines():
        fields = line.split('\t')
        if len(fields) == 3 and fields[0].strip().endswith(':'):
            code[int(fields[0].strip()[:-1], 16)] = bytes.fromhex(fields[1]), ' '.join(fields[2].split())
    rows = []
    for i, c in enumerate(entries):
        pc = start = labels[f'loop{i}']
        ops = body(c) + ['dec r10', f'jne {start:x} <loop{i}>']
        for expected in ops:
            raw, actual = code[pc]
            pc += len(raw)
            if 'swapmask' in expected:
                mask = labels['swapmask']
                expected = expected.replace('swapmask', hex(mask-pc)) + f' # {mask:x} <swapmask>'
            if expected == 'jne reject':
                expected = f"jne {labels[f'reject{i}']:x} <reject{i}>"
            if actual != expected:
                raise ValueError(f'{i}: {actual} != {expected}')
        if start%64 != c.offset or pc != labels[f'end{i}']:
            raise ValueError('wrong loop extent or placement')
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
