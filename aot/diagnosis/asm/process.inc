# Linux x86-64. Diagnostic domain: public nonnegative decimal sizes, optional
# fractional part, or missing. Reject malformed/out-of-range inputs explicitly.
.intel_syntax noprefix
.text
.global _start
_start:
    mov r12d, DEFAULT_N
    cmp qword ptr [rsp], 2
    jb .Lrun
    mov rsi, [rsp+16]
    xor r12d, r12d
.Ldigit:
    movzx eax, byte ptr [rsi]
    sub eax, '0'
    cmp eax, 9
    ja .Lbad
    imul r12, r12, 10
    add r12, rax
    cmp r12, MAX_N
    ja .Lbad
    inc rsi
    cmp byte ptr [rsi], 0
    je .Lrun
    cmp byte ptr [rsi], '.'
    jne .Ldigit
.Lfraction:
    inc rsi
    movzx eax, byte ptr [rsi]
    sub eax, '0'
    cmp eax, 9
    ja .Lbad
    cmp byte ptr [rsi+1], 0
    jne .Lfraction
.Lrun:
    call solve
    # rax, rdx, rcx are the one to three unsigned results.
    sub rsp, 96
    lea rsi, [rsp+95]
    mov byte ptr [rsi], 10
    mov r8, rax
    mov r9, rdx
    mov edi, 10
.if OUTPUTS == 3
    mov rax, rcx
    call .Ldigits
    dec rsi
    mov byte ptr [rsi], 9
.endif
.if OUTPUTS >= 2
    mov rax, r9
    call .Ldigits
    dec rsi
    mov byte ptr [rsi], 9
.endif
    mov rax, r8
    call .Ldigits
    lea rdx, [rsp+96]
    sub rdx, rsi
.Lwrite:
    mov eax, 1
    mov edi, 1
    syscall
    cmp rax, -4
    je .Lwrite
    test rax, rax
    jle .Lbad
    add rsi, rax
    sub rdx, rax
    jne .Lwrite
    xor edi, edi
    jmp .Lexit
.Lbad:
    mov edi, 1
.Lexit:
    mov eax, 60
    syscall
.Ldigits:
    xor edx, edx
    div rdi
    add dl, '0'
    dec rsi
    mov [rsi], dl
    test rax, rax
    jne .Ldigits
    ret

.macro allocate
    xor edi, edi
    mov edx, 3
    mov r10d, 34
    mov r8, -1
    xor r9d, r9d
    mov eax, 9
    syscall
    test rax, rax
    js .Lbad
.endm
