"""Public diagnostics only. No split selection or cost estimates."""
from itertools import product
import struct

import frontend
import readiness

SIZE = 8192
STREAM = 13
WIDTHS = (1, 2, 4, 8, 16, 32)
# Keep output slots far from the tested memory. Two 128-bit lanes per YMM.
SLOTS = 512
MASK = 128


def cases():
    # Identical operation multiset and dependency chains; change only order.
    for other, lanes, grouped in product(('ror', 'add', 'vpshufb'), (1, 2, 4), (False, True)):
        yield 'mixed', (other, lanes, grouped)
    for op, width, lanes in product(('vpshufb', 'vpshufd'), (16, 32), (1, 4)):
        yield 'shuffle', (op, width, lanes)
    # Compare the same overlap at three placements. The disjoint arm
    # shifts the load by two lines, preserving its offset within a line.
    for width in WIDTHS:
        shapes = [(width, 0)]
        if width == 1:
            shapes.append((8, -2))
        if width > 1:
            shapes += [(width, 1), (width//2, 0)]
        for (load, delta), edge, shift in product(shapes, (0, 2048, 4096), (0, 128)):
            addr = edge - width//2 if edge else 1536
            yield 'boundary', (width, load, addr, delta, shift)
    yield from frontend.cases()
    yield from readiness.cases()


def vector(width, i):
    return ('ymm' if width == 32 else 'xmm') + str(i)


def setup(kind, spec):
    if kind in readiness.KINDS:
        return readiness.setup(kind, spec, SLOTS)
    if kind in frontend.KINDS:
        return frontend.setup(kind, SLOTS)
    if kind == 'boundary':
        width = spec[0]
        if width < 16:
            return [], []
        lanes = 1
    elif kind == 'mixed':
        if spec[0] != 'vpshufb':
            return [], []
        width, lanes = 32, spec[1]
    else:
        _, width, lanes = spec
    before, after = [], []
    if spec[0] == 'vpshufb':
        before.append(f'vmovdqu {vector(width, 7)},[rdi+{MASK}]')
    for i in range(lanes):
        reg, slot = vector(width, i), SLOTS + 32*i
        before.append(f'vmovdqu {reg},[rdi+{slot}]')
        after.append(f'vmovdqu [rdi+{slot}],{reg}')
    return before, [*after, 'vzeroupper']


def access(width, address, store):
    size = {1: 'BYTE', 2: 'WORD', 4: 'DWORD', 8: 'QWORD', 16: 'XMMWORD', 32: 'YMMWORD'}[width]
    mem = f'{size} PTR [rdi+{address:#x}]'
    reg = {1: 'al', 2: 'ax', 4: 'eax', 8: 'rax', 16: 'xmm0', 32: 'ymm0'}[width]
    op = 'vmovdqu' if width >= 16 else 'mov'
    if store:
        return f'{op} {mem},{reg}'
    if width < 4:
        return f'movzx eax,{mem}'
    return f'{op} {reg},{mem}'


def body(kind, spec):
    if kind in readiness.KINDS:
        return readiness.body(kind, spec)
    if kind in frontend.KINDS:
        return frontend.body(kind, spec)
    if kind == 'boundary':
        width, load, addr, delta, shift = spec
        start = addr + delta + shift
        if width not in WIDTHS or load not in (width, width//2 if width > 1 else 8):
            raise ValueError('unsupported width pair')
        if not (1024 <= addr <= SIZE-width and 1024 <= start <= SIZE-load):
            raise ValueError('invalid memory range')
        # A contained scalar load feeding a vector store must cross back
        # into XMM. Keep that dependency explicit in both arms.
        ops = [access(width, addr, True), access(load, start, False)]
        if width == 16 and load == 8:
            ops.append('vmovq xmm0,rax')
        return 0, ops
    if kind == 'shuffle':
        op, width, lanes = spec
        source = vector(width, 7) if op == 'vpshufb' else '0x39'
        regs = [vector(width, i%lanes) for i in range(STREAM)]
        return 0, [f'{op} {r},{r},{source}' for r in regs]
    if kind != 'mixed':
        raise ValueError('unknown interaction')
    other, lanes, grouped = spec
    left, right = [], []
    for i in range(STREAM):
        lane = i%lanes
        left.append(f'imul r{8+lane},rcx')
        right.append({'ror': f'ror r{12+lane},0x7', 'add': f'add r{12+lane},rcx',
                      'vpshufb': f'vpshufb ymm{lane},ymm{lane},ymm7'}[other])
    return 0, left+right if grouped else [op for pair in zip(left, right) for op in pair]


PATTERN = bytes((i + (i >> 8)) & 255 for i in range(SIZE))


def initial():
    page = bytearray(PATTERN)
    page[MASK:MASK+32] = bytes(reversed(range(16)))*2
    return page


def reference(kind, spec, rounds, state, source):
    page = initial()
    if kind in readiness.KINDS:
        readiness.apply(kind, spec, rounds, state, source, page, SLOTS)
    elif kind in frontend.KINDS:
        frontend.apply(kind, spec, rounds, state, source, page, SLOTS)
    elif kind == 'boundary':
        width, load, addr, delta, shift = spec
        start = addr + delta + shift
        value = page[SLOTS:SLOTS+width] if width >= 16 else state[8].to_bytes(8, 'little')
        # A byte shifts monotonically out of the store or stays fixed.
        for _ in range(min(max(width, load)+1, rounds)):
            page[addr:addr+width] = value[:width]
            value = page[start:start+load].ljust(max(width, 8), b'\0')
        if width >= 16:
            page[SLOTS:SLOTS+width] = value
        if load <= 8:
            state[8] = int.from_bytes(value[:8], 'little')
    else:
        if kind == 'mixed':
            op, lanes, _ = spec
            width = 32
            mask = (1 << 64)-1
            for i in range(lanes):
                n = ((STREAM-1-i)//lanes+1) * rounds
                state[i] = state[i]*pow(source, n, 1 << 64) & mask
                x = state[i+4]
                if op == 'add':
                    state[i+4] = (x + n*source) & mask
                elif op == 'ror':
                    r = 7*n % 64
                    state[i+4] = ((x >> r) | (x << (64-r))) & mask
        else:
            op, width, lanes = spec
        if op in ('vpshufb', 'vpshufd'):
            for i in range(lanes):
                n = ((STREAM-1-i)//lanes+1) * rounds
                for j in range(SLOTS+32*i, SLOTS+32*i+width, 16):
                    block = page[j:j+16]
                    if op == 'vpshufb':
                        if n%2:
                            page[j:j+16] = block[::-1]
                    else:
                        offset = 4*(n%4)
                        page[j:j+16] = block[offset:] + block[:offset]
    return struct.pack('<9Q', *state) + page
