"""Register diagnostics: carry preservation, partial writes and integer division."""
from itertools import product

KINDS = ('carry', 'partial', 'division')
MASK = (1 << 64)-1


def cases():
    for spec in product((0, 5), (1, 4, 8, 16), (False, True)):
        yield 'carry', spec
    for spec in product((8, 16), (1, 4, 8, 16), (False, True)):
        yield 'partial', spec
    for spec in product(('div', 'idiv'), (32, 64), ('dividend', 'divisor'), (1, 4), (False, True)):
        yield 'division', spec


def inputs(spec):
    op, bits, axis, count, wide = spec
    if (op not in ('div', 'idiv') or bits not in (32, 64) or axis not in ('dividend', 'divisor')
            or count not in (1, 4)):
        raise ValueError('invalid division descriptor')
    if axis == 'dividend':
        x, y = ((1 << (bits-2))+12345 if wide else 12345), 7
    else:
        x, y = (1 << (bits-2))+12345, ((1 << (bits-4))+3 if wide else 11)
    return (-x if op == 'idiv' else x), y


def body(kind, spec):
    if kind == 'division':
        x, y = inputs(spec)
        op, bits, _, count, _ = spec
        high = ('cdq' if bits == 32 else 'cqo') if op == 'idiv' else 'xor edx,edx'
        divisor = 'r9d' if bits == 32 else 'r9'
        # Force identical immediate widths. Every divide starts from fresh
        # operands. Both results feed externally checked running sums.
        return 0, [f'movabs rax,{x & MASK:#x}', f'movabs r9,{y:#x}', high,
                   f'{op} {divisor}', 'add r10,rax', 'add r11,rdx']*count
    width, count, variant = spec
    if count not in (1, 4, 8, 16):
        raise ValueError('invalid unroll')
    if kind == 'carry' and width in (0, 5):
        test = f'bt rcx,{width:#x}'
        prefix = [test, 'inc r8'] if variant else ['inc r8', test]
        return 0, [*prefix, 'adc r9,rcx']*count
    if kind == 'partial' and width in (8, 16):
        dst, src = ('r8b', 'cl') if width == 8 else ('r8w', 'cx')
        write = f'movzx r8d,{src}' if variant else f'mov {dst},{src}'
        return 0, [write, 'add r8,rcx']*count
    raise ValueError('invalid operand descriptor')


def apply(kind, spec, rounds, state, source):
    if kind == 'division':
        x, y = inputs(spec)
        bits, count = spec[1], spec[3]
        q = abs(x)//y
        if x < 0:
            q = -q  # x86 truncates toward zero, not toward negative infinity.
        mask = (1 << bits)-1
        quotient, remainder = q & mask, (x-q*y) & mask
        state[8], state[1] = quotient, y
        state[2] = (state[2]+rounds*count*quotient) & MASK
        state[3] = (state[3]+rounds*count*remainder) & MASK
        state[7] = 0  # r15 is the trip counter; rdx belongs to div/idiv.
        return
    width, count, variant = spec
    n = rounds*count
    if kind == 'carry':
        state[0] = (state[0]+n) & MASK
        state[1] = (state[1]+n*(source+((source >> width) & 1))) & MASK
    else:
        low = (1 << width)-1
        step = (source & low)+source
        # Every partial write discards the previous low bits; the high
        # part advances by the same multiple of 2**width on every add.
        base = 0 if variant else (state[0] & ~low)+(n-1)*(step & ~low)
        state[0] = (base+step) & MASK
