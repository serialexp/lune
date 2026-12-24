"""Move the dependent slots of a fixed mixed vector chain, not the opcodes."""
from dataclasses import dataclass
from itertools import product
import sys

import composition
from composition import OPS, STREAM, predict, reference
import vector_image

NAME = 'slot-paths-v1'
ASSEMBLY = 'slot_paths.S'
SOURCES = ('slot_paths.py', 'composition.py', 'vector_image.py')
# Two homogeneous controls and two mixed chains on opposite sides of the
# previous NOP split. All carry the same predicted twelve cycles.
CHAINS = ('AAAAAA', 'MMMM', 'MMAAA', 'MAMAA')


@dataclass(frozen=True)
class Case:
    offset: int
    chain: str
    branch: bool
    slots: tuple[int, ...]


def earliest(stream, chain):
    cursor = 0
    for op in chain:
        index = stream.index(op, cursor)
        yield index
        cursor = index+1


def contrasts(chain):
    early = tuple(earliest(STREAM, chain))
    reverse = tuple(earliest(STREAM[::-1], chain[::-1]))
    late = tuple(len(STREAM)-1-i for i in reversed(reverse))
    # A precedes B in each changed position. Use both extreme embeddings
    # and both hybrids, so the three partial moves telescope to the whole.
    last_moved = early[:-1]+late[-1:]
    inner_moved = early[:1]+late[1:]
    yield 'last', early, last_moved
    yield 'interior', last_moved, inner_moved
    yield 'first', inner_moved, late
    yield 'whole', early, late


def pairs():
    for offset, branch, chain in product((0, 16, 32, 48), (True, False), CHAINS):
        for label, a, b in contrasts(chain):
            yield label, Case(offset, chain, branch, a), Case(offset, chain, branch, b)


def cases():
    for _, a, b in pairs():
        yield a
        yield b


def body(c):
    if (c.chain not in CHAINS or len(c.slots) != len(c.chain) or
            any(not 0 <= i < len(STREAM) for i in c.slots) or
            any(i >= j for i, j in zip(c.slots, c.slots[1:])) or
            ''.join(STREAM[i] for i in c.slots) != c.chain):
        raise ValueError('invalid chain embedding')
    ops = composition.body(c)
    for i, op in enumerate(STREAM):
        if i in c.slots:
            src = 'xmm0' if i == c.slots[0] else 'xmm1'
            ops[3+i] = f'{OPS[op]} xmm1,{src},xmm7'
        else:
            ops[3+i] = f'{OPS[op]} xmm2,xmm3,xmm7'
    return ops


def inspect(text, entries):
    return vector_image.inspect(text, entries, body, predict)


def build(root):
    return vector_image.build(root, sys.modules[__name__])


if __name__ == '__main__':
    vector_image.main(sys.modules[__name__])
