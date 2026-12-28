.equ DEFAULT_N, 0
.equ MAX_N, 16777216
.equ OUTPUTS, 1
.include "process.inc"
solve:
    xor eax, eax
    test r12, r12
    jz .Ldone
    # Control: constructs the 24-byte {first, second, third} record on the
    # stack each iteration and reads its fields back from memory.
    sub rsp, 32
    mov ecx, 1
    mov edx, 1
    mov r8d, 6
    xor r9d, r9d
.Lloop:
    mov [rsp], rcx
    mov [rsp+8], rdx
    mov [rsp+16], r8
    mov r10, [rsp+8]
    imul r10, [rsp+16]
    add rax, [rsp]
    add rax, r10
    inc rdx
    cmp edx, 31
    cmove edx, r9d
    inc r8
    inc rcx
    cmp rcx, r12
    jbe .Lloop
    add rsp, 32
.Ldone:
    ret
