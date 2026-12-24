"""Public operand-readiness controls; dependency depth is not an issue time."""
from itertools import product

KINDS = ('readiness', 'alias', 'pressure')
BASE = 1536
DEPTHS = (2, 12)
FANOUT = (8, 32, 64, 128)
LANES = 6


def cases():
    for spec in product(('store_address', 'store_data', 'load_address'), (0, 1, 128), DEPTHS, (False, True)):
        yield 'readiness', spec
    for spec in product(DEPTHS, (4032, 4096)):
        yield 'alias', spec
    for spec in product(('integer', 'vector', 'load'), FANOUT, (False, True)):
        yield 'pressure', spec


def setup(kind, spec, slot):
    if kind != 'pressure':
        return ['xor r9d,r9d'], []
    before = ['mov r8d,8', 'mov r9d,8']
    if spec[0] != 'vector':
        return before, []
    after = []
    for i in range(1, LANES+1):
        before.append(f'vmovdqu xmm{i},[rdi+{slot+16*i}]')
        after.append(f'vmovdqu [rdi+{slot+16*i}],xmm{i}')
    return before, [*after, 'vzeroupper']


def chain(depth):
    return ['imul r8,rcx']*depth


def body(kind, spec):
    if kind == 'pressure':
        unit, count, delayed = spec
        if count not in FANOUT or unit not in ('integer', 'vector', 'load'):
            raise ValueError('invalid fanout')
        src = 'r8' if delayed else 'r9'
        # Odd multiplier preserves the low nibble of 8. Carry the slow
        # producer across iterations, even in the ready-source control.
        ops = chain(16) + ['and r8,0xf']
        if unit == 'vector':
            ops.append(f'vmovq xmm0,{src}')
        for i in range(count):
            lane = i%LANES
            if unit == 'integer':
                ops.append(f'add r{10+lane},{src}')
            elif unit == 'vector':
                ops.append(f'vpaddq xmm{lane+1},xmm{lane+1},xmm0')
            else:
                ops.append(f'mov r{10+lane},QWORD PTR [rdi+{src}*1+{BASE+8*i:#x}]')
        return 0, ops

    if kind == 'alias':
        depth, delta = spec
        if delta not in (4032, 4096):
            raise ValueError('invalid alias distance')
        operand, delayed = 'store_address', True
    else:
        operand, delta, depth, delayed = spec
        if operand not in ('store_address', 'store_data', 'load_address') or delta not in (0, 1, 128):
            raise ValueError('invalid memory operand')
    if depth not in DEPTHS:
        raise ValueError('invalid dependency depth')
    # rcx == -1 mod 8. Even powers preserve the preceding load's low
    # three bits. Subtract and mask to obtain a data-dependent zero.
    ops = ['mov r8,rax', *chain(depth), 'sub r8,rax', 'and r8,0x7']
    index = 'r8' if delayed else 'r9'
    data = 'rax'
    store = f'rdi+{index}*1' if operand == 'store_address' else 'rdi'
    load = f'rdi+{index}*1' if operand == 'load_address' else 'rdi'
    if operand == 'store_data':
        ops.append(f'lea r10,[rax+{index}*1]')
        data = 'r10'
    ops.extend([f'mov QWORD PTR [{store}+{BASE:#x}],{data}',
                f'mov rax,QWORD PTR [{load}+{BASE+delta:#x}]'])
    return 0, ops


def apply(kind, spec, rounds, state, source, page, slot):
    if kind != 'pressure':
        delta = spec[1]
        depth = spec[0] if kind == 'alias' else spec[2]
        if pow(source, depth, 8) != 1:
            raise ValueError('nonzero address adjustment')
        state[0] = state[1] = 0
        # A shifted qword reaches a fixed point in eight steps. An extra
        # step commits its final value, including the store-data scratch.
        for _ in range(min(rounds, 9)):
            if spec[0] == 'store_data':
                state[2] = state[8]
            page[BASE:BASE+8] = state[8].to_bytes(8, 'little')
            state[8] = int.from_bytes(page[BASE+delta:BASE+delta+8], 'little')
        return
    if source%2 == 0:
        raise ValueError('invalid fanout source')
    state[0] = state[1] = 8
    unit, count, _ = spec
    for lane in range(LANES):
        hits = len(range(lane, count, LANES))
        increment = 8*hits*rounds
        if unit == 'integer':
            state[2+lane] = (state[2+lane]+increment) % (1 << 64)
        elif unit == 'vector':
            start = slot+16*(lane+1)
            value = int.from_bytes(page[start:start+8], 'little') + increment
            page[start:start+8] = (value % (1 << 64)).to_bytes(8, 'little')
        else:
            start = BASE+8+8*(lane+(hits-1)*LANES)
            state[2+lane] = int.from_bytes(page[start:start+8], 'little')
