.equ DEFAULT_N, 2880000
.equ MAX_N, 1000000000
.equ OUTPUTS, 3
.include "process.inc"
# Separate mutable captures per creation, two constant targets. No escaping
# closure identity; inline and retain each state across iterations.
.macro charge balance, miss, limit, decay
    add \balance, \decay
    mov eax, \limit
    cmp \balance, eax
    cmova \balance, eax
    mov esi, \balance
    sub esi, edi
    cmovae \balance, esi
    sbb eax, eax
    and eax, edi
    add \miss, rax
    mov eax, \balance
.endm
solve:
    mov r8d, 49
    mov r9d, 81
    xor edx, edx
    xor ecx, ecx
    xor r13d, r13d
    xor edi, edi
    xor r10d, r10d
    xor r11d, r11d
    xor ebp, ebp
    test r12, r12
    jz .Ldone
.Litem:
    add edi, 30
    inc r10d
    cmp r10d, 11
    jne .Lmod
    xor r10d, r10d
    inc edi
.Lmod:
    lea eax, [rdi-49]
    test eax, eax
    cmovns edi, eax
    inc ebp
    cmp ebp, 7
    jne .Lwhich
    xor ebp, ebp
.Lwhich:
    inc r11d
    cmp r11d, 3
    jne .Lb
    xor r11d, r11d
    charge r8d, rdx, 49, 11
    jmp .Lweight
.Lb:
    charge r9d, rcx, 81, 18
.Lweight:
    imul eax, ebp
    add r13, rax
    dec r12
    jne .Litem
.Ldone:
    mov rax, r13
    ret
