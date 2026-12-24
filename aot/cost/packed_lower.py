"""Legalize packed scalar effects into a bounded set of x86-64-v3 block plans."""
from dataclasses import dataclass
from itertools import product

from packed_ir import Decode, Encode, Program

WIDTHS = (4, 8, 16, 32)


@dataclass(frozen=True)
class Plan:
    blocks: tuple[tuple[int, int], ...]
    patch: int
    rebuild: bool
    mask: str
    reduction: str
    clean: bool
    count: int
    checksum_offset: int
    modulus: int
    magic: int

    @property
    def key(self):
        widths = '+'.join(str(width) for _, width in self.blocks)
        strategy = 'rebuild' if self.rebuild else 'byte'
        return f'{widths}-{strategy}-{self.mask}-{self.reduction}-vzu{int(self.clean)}'


def covers(size):
    # For each legal leading width, use the narrowest trailing operation
    # covering the remainder. Right-align it to stay inside the payload.
    # Overlap is legal only after proving identical lane writes below.
    if size <= 0 or size%4 or size > 2*max(WIDTHS):
        raise ValueError('requires one or two vector blocks')
    for first in WIDTHS:
        if first > size:
            break
        if first == size:
            yield ((0, first),)
            continue
        last = next((w for w in WIDTHS if size-first <= w < size), None)
        if last is not None:
            yield ((0, first), (size-last, last))


def reductions(modulus):
    # ceil(B/p) is exact over [0,limit] when limit*(M*p-B) < B.
    # Otherwise division is still legal; do not assume a reciprocal works.
    base = 1 << 64
    magic = (base+modulus-1)//modulus
    error = magic*modulus-base
    limit = (1 << 32)-1
    if (limit+modulus-1)*error < base:
        yield 'direct', magic
    yield 'divide', magic
    if limit*error < base and modulus < 1 << 31:
        # Two reduced operands sum to less than 2p; one subtract suffices.
        # subq sign extends its immediate, so reject unencodable moduli.
        yield 'early', magic


def plans(program: Program):
    program.validate()
    patch, add = program.operations[0], program.operations[-1]
    # Disjoint buffers + single definitions mean independent lanes can be
    # fused and reordered. Every byte must travel through the same lane in
    # both directions before we may compare registers instead of reloading.
    for op in program.operations:
        if isinstance(op, (Decode, Encode)) and op.offset != 2+4*op.slot:
            raise ValueError('noncontiguous or permuted lane mapping')
    checksum_offset = 2+4*add.slot
    for blocks in covers(program.size-2):
        # A shifted 8-byte load reads one byte beyond the first block. Its
        # last byte is discarded, but must still be inside the input region.
        rebuild = (patch.offset == checksum_offset == 2 and blocks[0][1] == 8
                   and 3+8 <= program.size)
        for prefix, mask, (method, magic), clean in product(
                (False, True) if rebuild else (False,), ('mem', 'reg'), reductions(add.modulus), (False, True)):
            yield Plan(blocks, patch.offset, prefix, mask, method, clean,
                       program.words, checksum_offset, add.modulus, magic)
