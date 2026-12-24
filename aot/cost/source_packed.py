"""Infer a private packed layout and a loop invariant from symbolic table effects."""
from dataclasses import dataclass
from hashlib import sha256

import packed_ir as ir
from source_eval import Builtin, Cell, Closure, Evaluator, integer, parse, require, tag


@dataclass(frozen=True)
class Bytes:
    # An exact unsigned base-256 expansion, most significant digit first.
    offsets: tuple[int, ...]


@dataclass(frozen=True)
class Shift:
    digits: Bytes


@dataclass(frozen=True)
class Word:
    slot: int
    skipped: int = 0


@dataclass(frozen=True)
class Digit:
    slot: int
    index: int


@dataclass(frozen=True)
class Sum:
    slot: int


@dataclass(frozen=True)
class Loop:
    program: ir.Program
    wire: bytes
    checksum: int
    source: str
    steps: int


LEFT, LOW, CARRY = object(), object(), object()


class Effects:
    def __init__(self, carry):
        self.carry = carry
        self.ops = []
        self.wire = self.values = self.out = None
        self.words = {}
        self.output = []
        self.compared = set()
        self.done = False

    def read(self, table, i):
        if table is self.wire:
            return table.items[i] if i < 2 else Bytes((i,))
        if table is self.values and i in self.words:
            return Word(i)
        if table is self.out and i < len(self.output):
            return self.output[i]
        raise ValueError('read before definition or foreign storage')

    def write(self, table, i, value):
        require(not self.done and i < len(table.items), 'late or growing store')
        if self.wire is None:
            require(value is LOW and i >= 2 and all(0 <= x < 256 for x in table.items), 'invalid byte patch')
            self.wire = table
            self.n = 256*table.items[0]+table.items[1]
            require(1 <= self.n <= 16 and len(table.items) == 2+4*self.n, 'inconsistent packed extent')
            self.ops.append(ir.PatchByte(i))
        elif isinstance(value, Bytes):
            if self.values is None: self.values = table
            require(table is self.values and table is not self.wire and len(table.items) == self.n
                    and not self.output and i not in self.words, 'aliased or repeated word write')
            offset = value.offsets[0]
            require(offset == 2+4*i and value.offsets == tuple(range(offset, offset+4)),
                    'not a contiguous BE32 in lane order')
            self.words[i] = value
            self.ops.append(ir.Decode(offset, i))
        else:
            if self.out is None: self.out = table
            require(len(self.words) == self.n and table is self.out and table not in (self.values, self.wire)
                    and len(table.items) == len(self.wire.items) and i == len(self.output), 'invalid output storage')
            if i < 2:
                require(integer(value) == self.wire.items[i], 'inconsistent header')
                if i == 1: self.ops.append(ir.Header(self.n))
            else:
                slot, index = divmod(i-2, 4)
                require(value == Digit(slot, index), 'invalid byte extraction')
                if index == 3: self.ops.append(ir.Encode(slot, i-3))
            self.output.append(value)

    def exact_unsigned(self, value):
        return isinstance(value, Word)

    def binary(self, op, a, b):
        if op == 'mod' and type(b) is int:
            if a is LEFT and b == 256: return LOW
            if isinstance(a, Word) and b == 256: return Digit(a.slot, 3-a.skipped)
            if isinstance(a, Sum) and 1 < b < 1 << 32: return ir.Accumulate(a.slot, b)
        if op == 'mul' and isinstance(a, Bytes) and integer(b) == 256 and len(a.offsets) < 4:
            return Shift(a)
        if op == 'add':
            if isinstance(a, Shift) and isinstance(b, Bytes) and len(b.offsets) == 1:
                return Bytes(a.digits.offsets+b.offsets)
            if a is CARRY and isinstance(b, Word) and not b.skipped: return Sum(b.slot)
        if op == 'idiv' and isinstance(a, Word) and not a.skipped and integer(b) in (256, 65536, 16777216):
            return Digit(a.slot, 0) if b == 16777216 else Word(a.slot, 2 if b == 65536 else 1)
        if op in ('eq', 'ne'):
            if isinstance(b, Bytes): a, b = b, a
            if isinstance(a, Bytes) and isinstance(b, Digit) and len(a.offsets) == 1:
                require(self.words[b.slot].offsets[b.index] == a.offsets[0], 'unproven equality')
                self.compared.add(a.offsets[0])
                return op == 'eq'
        raise ValueError('unproven symbolic operation: '+op)

    def assign(self, cell, value):
        if cell is self.carry:
            require(not self.done and isinstance(value, ir.Accumulate) and self.wire is not None and
                    len(self.output) == len(self.wire.items) and self.compared == set(range(2, len(self.output))),
                    'unproven round trip before carry')
            self.ops.extend((ir.RequireEqual(len(self.output)), value))
            self.done = True


def derive(exe, source):
    tree = parse(exe, source)
    require(len(tree) >= 2 and tag(tree[-2])[0] == 'numeric_for', 'expected final counted loop and result')
    vm = Evaluator()
    vm.block(tree[:-2], vm.env)
    loop = tag(tree[-2])[1]
    def ev(n): return vm.expr(n, vm.env)
    require(ev(loop['start']) is Builtin.input and integer(ev(loop['stop'])) == 1 and loop['step'] and
            integer(ev(loop['step'])) == -1 and loop['name'] != '_ENV', 'requires positive u32 countdown')
    kind, stmt = tag(tree[-1])
    require(kind == 'call' and tag(stmt)[0] == 'call', 'expected output call')
    call = tag(stmt)[1]
    require(tag(call['callee'])[0] == 'name' and ev(call['callee']) is Builtin.output and
            len(call['args']) == 1 and tag(call['args'][0])[0] == 'name', 'expected single output cell')
    carry = vm.env.get(tag(call['args'][0])[1])
    require(carry and carry.mutable, 'missing accumulator')
    initial = integer(carry.value)
    # Freeze every pre-existing binding, including shadowed closure captures.
    pending = list(vm.env.values())
    seen = set()
    while pending:
        cell = pending.pop()
        if cell in seen: continue
        seen.add(cell)
        if isinstance(cell.value, Closure): pending.extend(cell.value.captured.values())
        cell.mutable = cell is carry
    carry.value = CARRY
    fx = vm.effects = Effects(carry)
    frame = vm.env.copy()
    frame[loop['name']] = Cell(LEFT, False)
    vm.block(loop['body'], frame)
    require(fx.done and 0 <= initial < fx.ops[-1].modulus, 'unproven accumulator invariant')
    program = ir.Program(fx.n, tuple(fx.ops))
    program.validate()
    return Loop(program, bytes(fx.wire.items), initial, sha256(source).hexdigest(), vm.steps)


def describe(loop, rounds):
    from dataclasses import asdict
    return dict(source_sha256=loop.source, analysis_steps=loop.steps, rounds=rounds,
                initial_wire=loop.wire.hex(), initial_checksum=loop.checksum,
                private_layout=['u8', 'u32', 'u8'], words=loop.program.words,
                effects=[dict(op=type(op).__name__, **asdict(op)) for op in loop.program.operations])
