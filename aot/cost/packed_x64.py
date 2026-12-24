"""Offline SysV lowering. The scalar callable ABI scaffold is shared with the judge witnesses."""
from pathlib import Path
import sys

from packed_lower import Plan
import packed_vectors

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/'bounds'))
import witness


def body(plan: Plan):
    if plan.rebuild:
        yield 'movq 3(%rdi), %rax'
    yield f'movb %cl, {plan.patch}(%rdi)'
    if plan.rebuild:
        yield 'shlq $8, %rax'
        yield 'movb %cl, %al'
    *vectors, test = packed_vectors.allocate(packed_vectors.select(plan))
    yield from vectors
    header = int.from_bytes(plan.count.to_bytes(2, 'big'), 'little')
    yield f'movw $0x{header:04x}, (%rdx)'
    yield f'cmpw $0x{header:04x}, (%rdi)'
    yield 'jne .Lreject'
    yield test
    yield 'jnz .Lreject'
    # RDX is dead as an output pointer only after all materialized stores.
    yield 'bswapl %eax' if plan.rebuild else f'movbel {plan.checksum_offset}(%rdi), %eax'
    if plan.reduction != 'early':
        yield 'addq (%r8), %rax'
    if plan.reduction == 'divide':
        yield 'xorl %edx, %edx'
        yield 'divq .Lmod(%rip)'
    else:
        yield 'imulq .Lmagic(%rip), %rax'
        yield 'mulq .Lmod(%rip)'
    if plan.reduction == 'early':
        yield 'addq (%r8), %rdx'
        yield 'movq %rdx, %rax'
        yield f'subq ${plan.modulus}, %rdx'
        yield 'cmovbq %rax, %rdx'
    yield 'movq %rdx, (%r8)'
    yield 'movl $1, %eax'
    if plan.clean:
        yield 'vzeroupper'
    yield 'ret'


def emit(plan):
    return witness.emit(body(plan), magic=plan.magic, modulus=plan.modulus)
