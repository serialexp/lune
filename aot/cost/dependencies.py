"""Periodic true dependencies over bounded, disjoint byte-addressed state."""
from dataclasses import asdict, dataclass


@dataclass(frozen=True)
class Slice:
    space: str
    start: int
    size: int
    role: str


@dataclass(frozen=True)
class Operation:
    pc: int
    encoding: str
    text: str
    reads: tuple[Slice, ...]
    writes: tuple[Slice, ...]


def graph(ops, sizes):
    """Edge endpoints index the producer's writes and consumer's reads.

    Seed with the preceding iteration's final definitions. Only bytes never
    written by the loop are invariant inputs. No WAR/WAW edges for issue;
    architectural order and all stores remain in the operation stream.
    """
    if not 1 <= len(ops) <= 64:
        raise ValueError('unsupported trace length')
    if any(not 1 <= len(op.reads) + len(op.writes) <= 32 for op in ops):
        raise ValueError('unsupported operand count')
    last = {}
    for i, op in enumerate(ops):
        for part in (*op.reads, *op.writes):
            if not (0 <= part.start and 1 <= part.size <= 64 and
                    part.start + part.size <= sizes.get(part.space, 0)):
                raise ValueError(f'out of bounds: {part}')
        for j, part in enumerate(op.writes):
            for b in range(part.start, part.start + part.size):
                key = part.space, b
                if key in last and last[key][0] == i:
                    raise ValueError('overlapping outputs')
                last[key] = i, j, 1

    edges, inputs = [], []
    for i, op in enumerate(ops):
        for j, part in enumerate(op.reads):
            b, end = part.start, part.start + part.size
            while b < end:
                start = b
                source = last.get((part.space, b))
                b += 1
                while b < end and last.get((part.space, b)) == source:
                    b += 1
                span = dict(consumer=i, input=j, space=part.space, start=start, size=b-start)
                if source is None:
                    inputs.append(span)
                else:
                    producer, output, distance = source
                    edges.append(dict(**span, producer=producer, output=output,
                                      distance=distance, lag=None))
        for j, part in enumerate(op.writes):
            for b in range(part.start, part.start + part.size):
                last[part.space, b] = i, j, 0
    return dict(operations=[asdict(op) for op in ops], edges=edges, invariants=inputs)
