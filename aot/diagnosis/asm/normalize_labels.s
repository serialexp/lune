.equ DEFAULT_N, 422400
.equ MAX_N, 1000000000
.equ OUTPUTS, 2
.include "process.inc"
solve:
    # Immutable ASCII literals, pure known method calls. Fold normalization
    # (lowercase, collapse non-alphanumerics, trim separators), not selection.
    lea r13, [rip+labels]
    xor r8d, r8d
    xor r9d, r9d
    xor r10d, r10d
    xor r11d, r11d
    xor ebx, ebx
    mov ebp, 1000003
    test r12, r12
    jz .Ldone
.Litem:
    inc r8d
    inc r9d
    cmp r9d, 17
    jne .Lindex
    xor r9d, r9d
    inc r8d
.Lindex:
    lea eax, [r8-5]
    test eax, eax
    cmovns r8d, eax
    mov edi, r8d
    shl edi, 4
    add rdi, r13
    movzx ecx, byte ptr [rdi]
    add r11, rcx
    mov eax, ebx
    xor edx, edx
    div ecx
    movzx eax, byte ptr [rdi+rdx+1]
    imul r10d, r10d, 97
    add eax, r10d
    xor edx, edx
    div ebp
    mov r10d, edx
    inc ebx
    cmp ebx, r12d
    jb .Litem
.Ldone:
    mov eax, r10d
    mov rdx, r11
    ret
.section .rodata
.balign 16
labels:
    .byte 13
    .ascii "river-dock-22"
    .balign 16
    .byte 10
    .ascii "3rd-street"
    .balign 16
    .byte 9
    .ascii "gate-east"
    .balign 16
    .byte 9
    .ascii "south-lot"
    .balign 16
    .byte 7
    .ascii "ramp-se"
