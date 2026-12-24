"""Emit a standalone judge entry. Only round_trip is under optimization."""
import argparse
from pathlib import Path


# Scalar support for the judge's mandatory callable ABI; never score it here.
PREFIX = '''
.section .rodata
.p2align 6
.Lswap:
.byte 3,2,1,0,7,6,5,4,11,10,9,8,15,14,13,12
.byte 3,2,1,0,7,6,5,4,11,10,9,8,15,14,13,12
.Lmagic: .quad {magic}
.Lmod: .quad {modulus}
.text
.globl decode
decode:
    cmpq $2, %rsi
    jb .Lreject
    movzwl (%rdi), %eax
    rolw $8, %ax
    cmpq %rax, %rcx
    jne .Lreject
    leaq 2(,%rax,4), %rax
    cmpq %rsi, %rax
    jne .Lreject
    addq $2, %rdi
    jmp .Lcopy
.globl encode
encode:
    cmpq $65535, %rsi
    ja .Lreject
    leaq 2(,%rsi,4), %rax
    cmpq %rcx, %rax
    jne .Lreject
    movbe %si, (%rdx)
    addq $2, %rdx
    movq %rsi, %rcx
.Lcopy:
    testq %rcx, %rcx
    je .Lok
.Lloop:
    movbel -4(%rdi,%rcx,4), %eax
    movl %eax, -4(%rdx,%rcx,4)
    decq %rcx
    jne .Lloop
.Lok:
    movl $1, %eax
    ret
.Lreject:
    xorl %eax, %eax
    ret
.p2align 6
.globl round_trip
round_trip:
'''


def emit(code, *, magic=18446743945, modulus=1000000007):
    prefix = PREFIX.format(magic=magic, modulus=modulus)
    return prefix + ''.join('    ' + op + '\n' for op in code) + '.section .note.GNU-stack,"",@progbits\n'


if __name__ == '__main__':
    from search import body
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path)
    parser.add_argument('--patch', choices=('byte', 'word', 'rebuild'), default='byte')
    parser.add_argument('--checksum', choices=('direct', 'divide', 'early'), default='direct')
    parser.add_argument('--mask', choices=('mem', 'reg'), default='mem')
    parser.add_argument('--clean', action='store_true')
    parser.add_argument('--widths', choices=('8+32', '16+32', '32+8', '32+16', '32+32'), default='8+32')
    args = parser.parse_args()
    first, last = map(int, args.widths.split('+'))
    if args.patch == 'rebuild' and first != 8:
        parser.error('rebuild requires the 8+32 split')
    instructions = tuple(body(((0, first), (40-last, last)), args.mask, args.checksum, args.clean, args.patch))
    with args.destination.open('x') as file:
        file.write(emit(instructions))
    print(len(instructions), 'success-path instructions')
