"""Translate MAMAA and sweep either multiply-to-add edge in 18 slots."""
import sys

from slot_paths import Case
import composition
from composition import OPS, predict, reference
import vector_image

NAME = 'distance-v1'
ASSEMBLY = 'distance.S'
SOURCES = ('distance.py', 'slot_paths.py', 'composition.py', 'vector_image.py')
STREAM = 'AM'*9


def contrasts():
    for edge, old in ((0, (1, 10, 11, 12, 14)), (2, (1, 2, 3, 12, 14))):
        def fixed_mul(d):
            return (1, 1+d, 13, 14, 16) if edge == 0 else (1, 2, 3, 3+d, 16)

        def fixed_add(d):
            return (12-d, 12, 13, 14, 16) if edge == 0 else (1, 2, 14-d, 14, 16)

        # Both one-axis sweeps converge on the same maximal-distance path.
        for d in (7, 11):
            yield f'edge-{edge}-fix-mul', fixed_mul(9), fixed_mul(d)
            yield f'edge-{edge}-fix-add', fixed_add(9), fixed_add(d)
        yield f'edge-{edge}-shift', fixed_mul(9), fixed_add(9)
        yield f'edge-{edge}-whole', old, tuple(i+2 for i in old)
        yield f'edge-{edge}-extend', old, fixed_mul(11)
        yield f'edge-{edge}-suffix', old, fixed_mul(9)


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


def body(c):
    if (c.chain != 'MAMAA' or c.branch or tuple(sorted(set(c.slots))) != c.slots or
            any(not 0 <= i < len(STREAM) for i in c.slots) or
            ''.join(STREAM[i] for i in c.slots) != c.chain):
        raise ValueError('invalid distance path')
    # Reuse the frozen load and consumer sequences, not the 16-slot embedding.
    ops = composition.body(c)
    vector = []
    for i, op in enumerate(STREAM):
        if i in c.slots:
            src = 'xmm0' if i == c.slots[0] else 'xmm1'
            vector.append(f'{OPS[op]} xmm1,{src},xmm7')
        else:
            vector.append(f'{OPS[op]} xmm2,xmm3,xmm7')
    return ops[:3]+vector+ops[3+len(composition.STREAM):]


def inspect(text, entries):
    return vector_image.inspect(text, entries, body, predict)


def build(root):
    return vector_image.build(root, sys.modules[__name__])


if __name__ == '__main__':
    vector_image.main(sys.modules[__name__])
