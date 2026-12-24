"""Cross both interior slots of the 18-op path, including the distance-seven diagonal."""
from dataclasses import dataclass, replace
from itertools import combinations, product
import struct
import sys

import composition
import distance
import interactions
import slot_paths
import vector_image

NAME = 'crossed-v1'
ASSEMBLY = 'crossed.S'
SOURCES = ('crossed.py', *distance.SOURCES)
EARLY, MID, LATE = (3, 10), (5, 12), (7, 14)
MODES = ('base', 'branch', 'test-independent', 'vector-away', 'scalar-away',
         'add-fill', 'mul-fill', 'rename')


@dataclass(frozen=True)
class Case(slot_paths.Case):
    mode: str


def contrasts():
    for x, y in combinations((EARLY, MID, LATE), 2):
        yield 'translate', x, y, 'base'
    for m in (3, 5, 7):
        for a in (10, 12):
            yield 'move-add', (m, a), (m, a+2), 'base'
    for a in (10, 12, 14):
        for m in (3, 5):
            yield 'move-mul', (m, a), (m+2, a), 'base'
    yield 'opposite', (3, 14), (7, 10), 'base'


def matched(rows):
    for offset, (label, x, y, mode) in product((0, 16, 32, 48), rows):
        a = Case(offset, 'MAMAA', mode == 'branch', (1, 2, *x, 16), mode)
        b = replace(a, slots=(1, 2, *y, 16))
        yield label, a, b
        yield label, b, a


def pairs():
    yield from matched(contrasts())


def flatten(rows):
    for _, a, b in rows:
        yield a
        yield b


def cases():
    yield from flatten(pairs())


def body(c):
    if c.mode not in MODES or c.branch != (c.mode == 'branch'):
        raise ValueError('invalid intervention')
    ops = distance.body(replace(c, branch=False))
    if c.branch:
        ops[-2] = 'je reject'
    elif c.mode == 'test-independent':
        ops[-3] = 'vptest xmm3,xmm3'
    elif c.mode == 'vector-away':
        ops[2] = 'vmovq xmm0,QWORD PTR [rdi+0x42]'
    elif c.mode == 'scalar-away':
        ops[-1] = 'movbe eax,DWORD PTR [rdi+0x42]'
    elif c.mode in ('add-fill', 'mul-fill'):
        op = 'vpaddd' if c.mode == 'add-fill' else 'vpmulld'
        for i in range(len(distance.STREAM)):
            # Leave every possible chain slot untouched in BOTH arms.
            if i not in (1, 2, 3, 5, 7, 10, 12, 14, 16):
                ops[3+i] = f'{op} xmm2,xmm3,xmm7'
    elif c.mode == 'rename':
        src = 0
        for i, dst in zip(c.slots, (4, 5, 6, 4, 1), strict=True):
            op = composition.OPS[distance.STREAM[i]]
            ops[3+i] = f'{op} xmm{dst},xmm{src},xmm7'
            src = dst
    return ops


def reference(c, n):
    result = bytearray(composition.reference(c, n))
    page = interactions.initial()
    if c.mode == 'scalar-away':
        struct.pack_into('<Q', result, 0, int.from_bytes(page[66:70], 'big'))
    if c.mode == 'vector-away':
        words = struct.unpack('<4I', page[66:74]+bytes(8))
        # MAMAA with the constant three: ((3x + 3) * 3) + 3 + 3.
        struct.pack_into('<4I', result, 9*8+512, *((9*x+15) & 0xffffffff for x in words))
    return bytes(result)


def inspect(text, entries):
    return vector_image.inspect(text, entries, body, lambda _: None)


def build(root):
    return vector_image.build(root, sys.modules[__name__])


if __name__ == '__main__':
    vector_image.main(sys.modules[__name__])
