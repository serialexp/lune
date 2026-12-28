.equ DEFAULT_N, 0
.equ MAX_N, 16777216
.equ OUTPUTS, 1
.include "process.inc"
solve:
    xor eax, eax
    test r12, r12
    jz .Ldone
    # Inlined contribution(i) with non-escaping record fields scalar-replaced
    # in registers (no heap allocation, no closed-form polynomial collapse).
    mov ecx, 1
    mov edx, 1
    mov r8d, 6
    xor r9d, r9d
.Lloop:
    mov r10, rdx
    imul r10, r8
    add rax, rcx
    add rax, r10
    inc rdx
    cmp edx, 31
    cmove edx, r9d
    inc r8
    inc rcx
    cmp rcx, r12
    jbe .Lloop
.Ldone:
    ret
