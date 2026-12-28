.equ DEFAULT_N, 1234200
.equ MAX_N, 1000000000
.equ OUTPUTS, 2
.include "process.inc"
# Representation-only proxy: direct arrays and integer arithmetic but keep
# source loop structure, divisions, ring cursor, and conditional branches.
solve:
    sub rsp, 32
    xor eax, eax
    mov [rsp], rax
    mov [rsp+8], rax
    mov [rsp+16], rax
    mov [rsp+24], rax
    xor r8d, r8d
    xor r9d, r9d
    xor r10d, r10d
    xor ebx, ebx
    lea r11, [rip+weights]
    test r12, r12
    jz .Ldone
.Lsample:
    inc rbx
    imul rax, rbx, 71
    xor edx, edx
    mov ecx, 53
    div rcx
    mov edi, edx
    mov eax, ebx
    xor edx, edx
    mov ecx, 29
    div ecx
    xor edx, edx
    mov ecx, 117
    div ecx
    add edi, edx
    mov eax, ebx
    xor edx, edx
    mov ecx, 23
    div ecx
    test edx, edx
    jne .Lfilter
    add edi, 80
.Lfilter:
    mov [rsp+4*r10], edi
    mov esi, r10d
    mov ecx, 7
    xor eax, eax
.Ltap:
    mov edx, [rsp+4*rsi]
    imul edx, [r11+4*rcx-4]
    add eax, edx
    dec esi
    jns .Lnext
    mov esi, 6
.Lnext:
    dec ecx
    jne .Ltap
    cdq
    mov ecx, 21
    idiv ecx
    sar edx, 31
    add eax, edx
    sub edi, eax
    cmp edi, 55
    jle .Laccepted
    inc r9d
.Laccepted:
    imul edi, edi
    add r8, rdi
    inc r10d
    cmp r10d, 7
    jne .Ladvance
    xor r10d, r10d
.Ladvance:
    cmp rbx, r12
    jb .Lsample
.Ldone:
    mov rax, r8
    mov edx, r9d
    add rsp, 32
    ret
.section .rodata
weights: .long -2,3,6,7,6,3,-2
