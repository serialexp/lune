.intel_syntax noprefix
.text
.globl cli_start
cli_start:
    mov rdi, [rsp]
    lea rsi, [rsp+8]
    lea rdx, [rip+.Lwrite]
    call validate_argv
    mov edi, eax
    mov eax, 60
    syscall
    ud2
.Lwrite:
    mov eax, 1
    syscall
    ret

# One pass, byte-exact reads. Check the first continuation against a
# lead-specific inclusive range, then consume any remaining continuations.
.globl validate_argv
validate_argv:
    cmp rdi, 1
    jbe .Lok
    lea rdi, [rsi+rdi*8]
.Lnext:
    add rsi, 8
    cmp rsi, rdi
    je .Lok
    mov rcx, [rsi]
.Lascii:
    movzx eax, byte ptr [rcx]
    inc rcx
    test al, al
    jg .Lascii
    je .Lnext
    cmp al, 0xc2
    jb .Lbad
    cmp al, 0xdf
    jbe .Llast
    mov r8b, 0x80
    mov r9b, 0xbf
    cmp al, 0xef
    ja .Lfour
    mov r10d, 1
    cmp al, 0xe0
    jne .Lsurrogate
    mov r8b, 0xa0
    jmp .Lfirst
.Lsurrogate:
    cmp al, 0xed
    jne .Lfirst
    mov r9b, 0x9f
    jmp .Lfirst
.Lfour:
    cmp al, 0xf4
    ja .Lbad
    mov r10d, 2
    cmp al, 0xf0
    jne .Lmaximum
    mov r8b, 0x90
    jmp .Lfirst
.Lmaximum:
    cmp al, 0xf4
    jne .Lfirst
    mov r9b, 0x8f
.Lfirst:
    mov al, [rcx]
    cmp al, r8b
    jb .Lbad
    cmp al, r9b
    ja .Lbad
    inc rcx
    cmp r10d, 1
    je .Llast
    mov al, [rcx]
    sub al, 0x80
    cmp al, 0x3f
    ja .Lbad
    inc rcx
.Llast:
    mov al, [rcx]
    sub al, 0x80
    cmp al, 0x3f
    ja .Lbad
    inc rcx
    jmp .Lascii
.Lok:
    xor eax, eax
    ret
.Lbad:
    push r12
    push r13
    push r14
    mov r12, rdx
    lea r13, [rip+.Lmsg]
    mov r14d, 56
.Lretry:
    mov edi, 2
    mov rsi, r13
    mov rdx, r14
    call r12
    cmp rax, -4
    je .Lretry
    test rax, rax
    jle .Lfail
    add r13, rax
    sub r14, rax
    jne .Lretry
    mov eax, 1
    jmp .Lreturn
.Lfail:
    mov eax, 2
.Lreturn:
    pop r14
    pop r13
    pop r12
    ret
.section .rodata
.Lmsg:
    .ascii "mahina: error: command-line argument is not valid UTF-8\n"
.section .note.GNU-stack,"",@progbits
