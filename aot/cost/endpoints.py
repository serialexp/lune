"""Counterbalanced endpoint and tail moves in the NOP MAMAA path."""
import sys

from slot_paths import Case, body, inspect, reference
import vector_image

NAME = 'endpoints-v1'
ASSEMBLY = 'endpoints.S'
SOURCES = ('endpoints.py', 'slot_paths.py', 'composition.py', 'vector_image.py')


def contrasts():
    early = (1, 2, 3, 12, 14)
    late = (1, 10, 11, 12, 14)
    yield 'fast-pair', early, late
    yield 'late-control', late, (1, 2, 11, 12, 14)
    for a in (2, 4, 6, 8):
        prefix = (1, a, a+1)
        yield 'tail', prefix+(10, 14), prefix+(12, 14)
        yield 'last', prefix+(10, 14), prefix+(10, 12)
    # With the rightmost four slots packed, vary just the leading gap.
    for first in (3, 5, 7, 9):
        yield 'first', late, (first, *late[1:])
    # Translate the head or tail as a unit, preserving its
    # internal distances. The gap to the opposite end necessarily changes.
    yield 'head-block', early, (3, 4, 5, 12, 14)
    yield 'tail-block', late, (1, 8, 9, 10, 12)


def pairs():
    for offset in (0, 16, 32, 48):
        for label, x, y in contrasts():
            a = Case(offset, 'MAMAA', False, x)
            b = Case(offset, 'MAMAA', False, y)
            yield label, a, b
            yield label, b, a


def cases():
    for _, a, b in pairs():
        yield a
        yield b


def build(root):
    return vector_image.build(root, sys.modules[__name__])


if __name__ == '__main__':
    vector_image.main(sys.modules[__name__])
