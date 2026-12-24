"""Translate an adjacent or separated add/multiply pair within MAMAA."""
from itertools import product
import sys

from slot_paths import Case, body, inspect, reference
import vector_image

NAME = 'spacing-v1'
ASSEMBLY = 'spacing.S'
SOURCES = ('spacing.py', 'slot_paths.py', 'composition.py', 'vector_image.py')


def contrasts():
    # Triangular grid: A in 2/4/6/8, M in 3/5/7/9, A before M.
    # For each gap compare every translation to the leftmost pair.
    for gap in (1, 3, 5):
        for start in range(4, 10-gap, 2):
            yield 'translate', (2, 2+gap), (start, start+gap)
    # Break adjacency at fixed A, then repeat with M fixed. Use every
    # longer gap with fixed A; with fixed M test nearest and widest at 9
    # and widest at 5 and 7. These are not independent factorial factors.
    for start in (2, 4, 6):
        for end in range(start+3, 10, 2):
            yield 'fix-add', (start, start+1), (start, end)
    for end in (5, 7, 9):
        yield 'fix-mul', (end-1, end), (2, end)
    yield 'fix-mul', (8, 9), (6, 9)


def pairs():
    for offset, tail in product((0, 16, 32, 48), (10, 12)):
        for label, a, b in contrasts():
            yield (label, Case(offset, 'MAMAA', False, (1, *a, tail, 14)),
                   Case(offset, 'MAMAA', False, (1, *b, tail, 14)))


def cases():
    for _, a, b in pairs():
        yield a
        yield b


def build(root):
    return vector_image.build(root, sys.modules[__name__])


if __name__ == '__main__':
    vector_image.main(sys.modules[__name__])
