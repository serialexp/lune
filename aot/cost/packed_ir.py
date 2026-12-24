"""Straight-line packed-buffer semantics. No physical registers or vector widths."""
from dataclasses import dataclass
from struct import pack_into, unpack_from


@dataclass(frozen=True)
class PatchByte:
    offset: int  # low byte of the runtime counter


@dataclass(frozen=True)
class Decode:
    offset: int  # wire BE32 -> native values[slot]
    slot: int


@dataclass(frozen=True)
class Header:
    count: int  # BE16 at out[0:2]


@dataclass(frozen=True)
class Encode:
    slot: int  # native values[slot] -> out BE32
    offset: int


@dataclass(frozen=True)
class RequireEqual:
    length: int  # failure exits before the accumulator write


@dataclass(frozen=True)
class Accumulate:
    slot: int
    modulus: int


@dataclass(frozen=True)
class Program:
    words: int
    operations: tuple[PatchByte | Decode | Header | Encode | RequireEqual | Accumulate, ...]
    disjoint: bool = True

    @property
    def size(self):
        return 2+4*self.words

    def validate(self):
        if not self.disjoint or not 1 <= self.words <= 65535:
            raise ValueError('requires nonempty disjoint packed regions')
        defined, encoded = set(), set()
        header = checked = False
        for i, op in enumerate(self.operations):
            if i == 0:
                if not isinstance(op, PatchByte) or not 2 <= op.offset < self.size:
                    raise ValueError('expected in-bounds payload update')
            elif isinstance(op, Decode):
                if (checked or not 0 <= op.slot < self.words or op.slot in defined or
                        not 2 <= op.offset <= self.size-4):
                    raise ValueError('invalid decode')
                defined.add(op.slot)
            elif isinstance(op, Header):
                if checked or header or op.count != self.words:
                    raise ValueError('invalid output header')
                header = True
            elif isinstance(op, Encode):
                if (checked or op.slot not in defined or op.offset in encoded or
                        not 2 <= op.offset <= self.size-4 or (op.offset-2)%4):
                    raise ValueError('invalid encode')
                encoded.add(op.offset)
            elif isinstance(op, RequireEqual):
                if (checked or not header or len(defined) != self.words or
                        len(encoded) != self.words or op.length != self.size):
                    raise ValueError('incomplete materialization or comparison')
                checked = True
            elif isinstance(op, Accumulate):
                if (not checked or i != len(self.operations)-1 or op.slot not in defined or
                        not 1 < op.modulus < 1 << 32):
                    raise ValueError('invalid guarded accumulator')
            else:
                raise ValueError('unknown or misplaced effect')
        if not checked or not isinstance(self.operations[-1], Accumulate):
            raise ValueError('missing guarded accumulator')


def round_trip(words=10, *, offset=2, slot=0, modulus=1_000_000_007):
    if not 1 <= words <= 65535:
        raise ValueError('unrepresentable nonempty count')
    ops = [PatchByte(offset)]
    ops.extend(Decode(2+4*i, i) for i in range(words))
    ops.append(Header(words))
    ops.extend(Encode(i, 2+4*i) for i in range(words))
    ops.extend((RequireEqual(2+4*words), Accumulate(slot, modulus)))
    program = Program(words, tuple(ops))
    program.validate()
    return program


def execute(program, wire, values, out, left, checksum):
    """Scalar test oracle. Mutable buffers are distinct owned objects, never views."""
    program.validate()
    if (type(wire) is not bytearray or type(out) is not bytearray or type(values) is not list or
            wire is out or len(wire) != program.size or len(out) != program.size or
            len(values) != program.words or not 0 < left < 1 << 32 or
            not 0 <= checksum < program.operations[-1].modulus):
        raise ValueError('invalid entry contract')
    for op in program.operations:
        if isinstance(op, PatchByte):
            wire[op.offset] = left & 255
        elif isinstance(op, Decode):
            values[op.slot] = unpack_from('>I', wire, op.offset)[0]
        elif isinstance(op, Header):
            out[:2] = op.count.to_bytes(2, 'big')
        elif isinstance(op, Encode):
            pack_into('>I', out, op.offset, values[op.slot])
        elif isinstance(op, RequireEqual):
            if wire != out:
                return False, checksum
        elif isinstance(op, Accumulate):
            return True, (checksum+values[op.slot]) % op.modulus
