"""Frozen v1 case descriptors. Never enumerate the private partition during fitting."""
from hashlib import sha256
from itertools import product

# Each pair changes only the indicated factor. Base contexts are disjoint.
AXES = {
    'port': (('add', 'xor', 'imul', 'bswap'), (2, 4, 6, 8), (0, 16, 32, 48)),
    'latency': (('add', 'imul', 'bswap', 'ror'), (8, 16, 24, 32), (0, 16, 32, 48)),
    'front': (('add', 'xor'), (8, 16, 32, 64), (0, 8, 16, 24, 32, 40, 48, 56)),
    'forward': (((8, 8, 0), (8, 4, 0), (8, 4, 2), (1, 8, -2)),
                (0, 2, 4, 8), (0, 16, 32, 48)),
}


def contexts(kind, seed=None):
    pool = list(product(*AXES[kind]))
    # Training uses only the even parity half. The other half is sealed.
    width = len(AXES[kind][2])
    rows = [v for i, v in enumerate(pool) if (i + i//width + i//(width*4)) % 2 == (seed is not None)]
    if seed is None:
        return rows
    if len(seed) != 32:
        raise ValueError('expected 32-byte holdout seed')
    return sorted(rows, key=lambda v: sha256(seed + repr((kind, v)).encode()).digest())[:20]

def pairs(kind, seed=None):
    # Last field: sweeps, recurrence count, extra padding, or load shift.
    values = {'port': (1, 2), 'latency': (1, 2), 'front': (0, 7), 'forward': (0, 128)}
    a, b = values[kind]
    return [(row + (a,), row + (b,)) for row in contexts(kind, seed)]
