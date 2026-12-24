"""Matched public front-end controls. No assumption that adjacent ops fuse."""
from itertools import product

KINDS = ('fusion', 'calls', 'transition')


def cases():
    for spec in product(('test rcx,rcx', 'cmp rcx,0x0'), (1, 8), (0, 11, 27, 59), (False, True)):
        yield 'fusion', spec
    for spec in product((1, 4, 16), (0, 13, 29, 61), (False, True)):
        yield 'calls', spec
    for spec in product(('legacy', 'vex'), (1, 4), (False, True)):
        yield 'transition', spec


def setup(kind, slot):
    if kind == 'calls':
        # Four callee saves leave rsp = 8 mod 16. Align both arms identically.
        return ['sub rsp,8'], ['add rsp,8']
    if kind == 'transition':
        return ([f'vmovdqu xmm1,[rdi+{slot}]'],
                [f'vmovdqu [rdi+{slot}],xmm1', 'vzeroupper'])
    return [], []


def body(kind, spec):
    if kind == 'fusion':
        flags, count, offset, separated = spec
        # rcx is a nonzero constant. A taken edge would skip the accumulator.
        prefix = [flags, 'nop'] if separated else ['nop', flags]
        return offset, [*prefix, 'je end']*count + ['add r8,rcx']
    if kind == 'calls':
        count, offset, called = spec
        return offset, ['call helper' if called else 'add rax,rcx']*count
    encoding, count, clear = spec
    # Consume the high half before clearing it. Both arms have the same live
    # values, loop length and instruction count; no upper-half recurrence.
    add = 'paddq xmm1,xmm2' if encoding == 'legacy' else 'vpaddq xmm1,xmm1,xmm2'
    return 0, ['vmovq xmm0,rax', 'vpbroadcastq ymm0,xmm0', 'vextracti128 xmm2,ymm0,0x1',
               'vzeroupper' if clear else 'nop DWORD PTR [rax]', add]*count


def apply(kind, spec, rounds, state, source, page, slot):
    if kind == 'transition':
        for start in (slot, slot+8):
            value = int.from_bytes(page[start:start+8], 'little') + rounds*spec[1]*state[8]
            page[start:start+8] = (value % (1 << 64)).to_bytes(8, 'little')
    else:
        adds = spec[0] if kind == 'calls' else 1
        register = 8 if kind == 'calls' else 0
        state[register] = (state[register] + rounds*adds*source) % (1 << 64)
