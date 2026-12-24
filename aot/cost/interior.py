"""One-axis sweeps of the three interior operations in fixed-endpoint vector paths."""
from dataclasses import replace
import sys

from slot_paths import Case, STREAM, body, contrasts, inspect, reference
import vector_image

NAME = 'interior-v1'
ASSEMBLY = 'interior.S'
SOURCES = ('interior.py', 'slot_paths.py', 'composition.py', 'vector_image.py')
CHAINS = ('MMAAA', 'MAMAA')


def sweep(chain):
    if chain not in CHAINS:
        raise ValueError('expected a five-operation mixed chain')
    # Traverse the previous interior contrast backwards through the slots:
    # move the last interior operation first so the next axis has full room.
    _, current, target = next(row for row in contrasts(chain) if row[0] == 'interior')
    for index in (3, 2, 1):
        for slot in range(current[index]+1, current[index+1]):
            if STREAM[slot] == chain[index]:
                moved = current[:index]+(slot,)+current[index+1:]
                yield index, current, moved
        current = current[:index]+target[index:]


def pairs():
    for offset in (0, 16, 32, 48):
        for chain in CHAINS:
            for index, start, end in sweep(chain):
                a = Case(offset, chain, False, start)
                b = replace(a, slots=end)
                yield f'axis-{index}', a, b
                # Pair the extreme move with JE as well. The next slot of
                # the same opcode is two positions later in this stream.
                if end[index]+2 >= end[index+1]:
                    yield f'axis-{index}', replace(a, branch=True), replace(b, branch=True)
        # Additional middle sweeps: narrow the available range by one
        # matching opcode at each end, holding both neighbours fixed.
        for chain in CHAINS:
            _, early, late = next(row for row in contrasts(chain) if row[0] == 'interior')
            start = (early[0], early[1]+2, early[2]+2, late[3]-2, late[4])
            a = Case(offset, chain, False, start)
            for slot in range(start[2]+2, start[3], 2):
                yield 'narrow-middle', a, replace(a, slots=start[:2]+(slot,)+start[3:])
            # Shift the left neighbour only relative to the wide background.
            end = start[:2]+late[2:]
            yield 'left-middle', replace(a, slots=start[:3]+late[3:]), replace(a, slots=end)


def cases():
    for _, a, b in pairs():
        yield a
        yield b


def build(root):
    return vector_image.build(root, sys.modules[__name__])


if __name__ == '__main__':
    vector_image.main(sys.modules[__name__])
