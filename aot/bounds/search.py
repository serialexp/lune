"""Minimum dynamic instruction count in the v1 block grammar, not all x86."""
from itertools import product

# One contiguous, in-bounds load or store per memory instruction.
WIDTHS = (1, 2, 4, 8, 16, 32)
BLOCKS = (4, 8, 16, 32)


def transfers(size, widths=WIDTHS):
    """Exact minimum to cover size bytes; the last interval can overlap."""
    if size < 0 or any(w <= 0 for w in widths):
        raise ValueError('invalid extent or width')
    if not size:
        return 0
    width = max(w for w in widths if w <= size)
    return (size + width - 1) // width


def covers(words, widths=BLOCKS):
    """Irredundant interval covers on word boundaries, including overlap.

    Increasing right endpoints; in a minimal cover each block has a private
    word, so a new start must lie strictly past the penultimate endpoint
    (endpoints are exclusive, touching is fine only for adjacent blocks).
    """
    if not 1 <= words <= 10 or any(w not in BLOCKS for w in widths):
        raise ValueError('invalid domain')
    # Deliberately bounded: interval enumeration grows exponentially.
    end = words * 4

    def extend(prev, right, path):
        if right == end:
            yield path
            return
        for width in widths:
            for start in range(max(prev + 4, right + 4 - width), min(right, end - width) + 1, 4):
                yield from extend(right, start + width, path + ((start, width),))

    yield from extend(-4, 0, ())


def vector(i, offset, width, mask):
    """Low XMM lanes suffice for a short block; VEX clears upper lanes."""
    reg = 'ymm' if width == 32 else 'xmm'
    load = {4: 'vmovd', 8: 'vmovq', 16: 'vmovdqu', 32: 'vmovdqu'}[width]
    src = f'%{reg}0'
    temp = f'%{reg}1'
    control = f'%{reg}3' if mask == 'reg' else '.Lswap(%rip)'
    diff = f'%{reg}2' if i == 0 else temp
    yield f'{load} {offset+2}(%rdi), {src}'
    yield f'vpshufb {control}, {src}, {temp}'
    yield f'{load} {temp}, {offset}(%rsi)'
    yield f'vpshufb {control}, {temp}, {temp}'
    yield f'{load} {temp}, {offset+2}(%rdx)'
    yield f'vpxor {src}, {temp}, {diff}'
    if i:
        yield 'vpor %ymm1, %ymm2, %ymm2'


def body(layout, mask='mem', checksum='direct', clean=False, patch='byte'):
    """Return just the success trace. RDX becomes scratch after the last store."""
    if mask not in ('mem', 'reg') or checksum not in ('direct', 'divide', 'early') or patch not in ('byte', 'word', 'rebuild'):
        raise ValueError('unknown instruction choice')
    if patch == 'rebuild' and layout != ((0, 8), (8, 32)):
        raise ValueError('rebuild requires the 8+32 split')
    if patch == 'rebuild':
        # Only for an eight-byte prefix followed by the remaining 32 bytes.
        yield 'movq 3(%rdi), %rax'
        yield 'movb %cl, 2(%rdi)'
        yield 'shlq $8, %rax'
        yield 'movb %cl, %al'
    elif patch == 'byte':
        yield 'movb %cl, 2(%rdi)'
    else:
        yield 'movl 2(%rdi), %eax'
        yield 'movb %cl, %al'
        yield 'movl %eax, 2(%rdi)'
    if mask == 'reg':
        yield 'vmovdqa .Lswap(%rip), %ymm3'
    for i, (offset, width) in enumerate(layout):
        block = vector(i, offset, width, mask)
        if patch == 'rebuild' and i == 0:
            next(block)  # the prefix already lives in RAX
            yield 'vmovq %rax, %xmm0'
        yield from block
    yield 'movw $0x0a00, (%rdx)'
    yield 'cmpw $0x0a00, (%rdi)'
    yield 'jne .Lreject'
    yield 'vptest %ymm2, %ymm2'
    yield 'jnz .Lreject'
    yield 'bswapl %eax' if patch != 'byte' else 'movbel 2(%rdi), %eax'
    if checksum == 'direct':
        yield 'addq (%r8), %rax'
        yield 'imulq .Lmagic(%rip), %rax'
        yield 'mulq .Lmod(%rip)'
    elif checksum == 'divide':
        yield 'addq (%r8), %rax'
        yield 'xorl %edx, %edx'
        yield 'divq .Lmod(%rip)'
    else:
        yield 'imulq .Lmagic(%rip), %rax'
        yield 'mulq .Lmod(%rip)'
        yield 'addq (%r8), %rdx'
        yield 'movq %rdx, %rax'
        yield 'subq $1000000007, %rdx'
        yield 'cmovbq %rax, %rdx'
    yield 'movq %rdx, (%r8)'
    yield 'movl $1, %eax'
    if clean:
        yield 'vzeroupper'
    yield 'ret'


def memory_floor():
    # Header and 39 unmodified bytes, then old checksum (at least 30 bits).
    reads = transfers(41) + transfers(4)
    writes = sum(map(transfers, (1, 40, 42, 8)))
    return reads, writes


def search():
    for layout in covers(10):
        patches = ('byte', 'word', 'rebuild') if layout == ((0, 8), (8, 32)) else ('byte', 'word')
        for options in product(('mem', 'reg'), ('direct', 'divide', 'early'),
                               (False, True), patches):
            yield layout, options, tuple(body(layout, *options))


if __name__ == '__main__':
    from collections import Counter
    reads, writes = memory_floor()
    print('minimum data addresses:', reads, 'reads +', writes, 'writes')
    print('optimistic store floor at two stores per cycle:', writes / 2)
    counts = Counter(len(code) for _, _, code in search())
    print('minimum:', min(counts), 'ties:', counts[min(counts)], 'total:', counts.total())
    for layout, options, code in search():
        if len(code) == min(counts):
            print(layout, options)
