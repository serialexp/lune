.equ DEFAULT_N, 315000
.equ MAX_N, 16000000
.equ OUTPUTS, 1
.include "process.inc"
solve:
    xor eax, eax
    test r12, r12
    jz .Ldone
    # Non-aliasing ping-pong buffers. Pack key:tag so a single unsigned
    # comparison orders equal keys by original index (stable).
    mov rsi, r12
    shl rsi, 4
    allocate
    mov r13, rax
    lea r14, [rax+r12*8]
    mov eax, 27
    mov r8d, 65521
    mov r9d, 703
    xor ecx, ecx
.Linit:
    imul eax, eax, 62
    add eax, 37
    xor edx, edx
    div r8d
    mov esi, edx
    mov eax, edx
    xor edx, edx
    div r9d
    inc ecx
    mov [r13+8*rcx-8], ecx
    mov [r13+8*rcx-4], edx
    mov eax, esi
    cmp ecx, r12d
    jb .Linit
    mov r15d, 1
.Lpass:
    cmp r15, r12
    jae .Lsum
    xor ebx, ebx
.Lrunpair:
    lea r8, [rbx+r15]
    lea r9, [r8+r15]
    cmp r8, r12
    cmova r8, r12
    cmp r9, r12
    cmova r9, r12
    mov r10, r8
    mov rbp, rbx
.Lmerge:
    cmp rbx, r8
    je .Lright
    cmp r10, r9
    je .Lleft
    mov rax, [r13+8*rbx]
    mov rdx, [r13+8*r10]
    cmp rax, rdx
    cmova rax, rdx
    setb dl
    movzx edx, dl
    add rbx, rdx
    inc r10
    sub r10, rdx
    mov [r14+8*rbp], rax
    inc rbp
    jmp .Lmerge
.Lleft:
    mov r10, rbx
.Lright:
    lea rsi, [r13+8*r10]
    lea rdi, [r14+8*rbp]
    mov rcx, r9
    sub rcx, rbp
    rep movsq
    mov rbx, r9
    cmp rbx, r12
    jb .Lrunpair
    xchg r13, r14
    add r15, r15
    jmp .Lpass
.Lsum:
    xor eax, eax
    xor ecx, ecx
    xor r8d, r8d
.Litem:
    inc r8d
    cmp r8d, 41
    jne .Ltag
    xor r8d, r8d
.Ltag:
    mov edx, [r13+8*rcx]
    mov edi, [r13+8*rcx+4]
    inc ecx
    imul rdx, r8
    imul rdi, rcx
    add rax, rdx
    add rax, rdi
    cmp ecx, r12d
    jb .Litem
    xor edx, edx
    mov edi, 999983
    div rdi
    mov rax, rdx
.Ldone:
    ret
