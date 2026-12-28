# steps: live buffers, cycles, grow flag. The extent is always argv[1].
.intel_syntax noprefix
.text
.globl cli_start
cli_start:
    mov rdi,[rsp]
    lea rsi,[rsp+8]
    lea rdx,[rip+.Lwrite]
    call validate_argv
    test eax,eax
    jnz .Lexit
    cmp qword ptr [rsp],2
    jne .Lbad
    mov rdi,[rsp+16]
    xor esi,esi
.Llen:
    cmp byte ptr [rdi+rsi],0
    je .Lparse
    inc rsi
    jmp .Llen
.Lparse:
    xor edx,edx
    call parse_number
    cmp edx,1
    jne .Lbad
    cmp rax,1048576
    ja .Lbad
    mov r12,rax
    sub rsp,256
    mov rdi,rsp
    xor eax,eax
    mov ecx,32
    rep stosq
    xor r13d,r13d                 # accumulated digest
    mov r14d,1                    # cycle
.Lcycle:
    mov r15d,1                    # one-based buffer number
    mov rbp,rsp
.Lbuffer:
    mov rdi,rbp
    mov rsi,r12
    cmp qword ptr [rip+steps+16],0
    je .Lalloc
    xor esi,esi
.Lalloc:
    call alloc_dense
    test eax,eax
    jnz .Lbad
    xor ebx,ebx
    test r12,r12
    jz .Lnext
    cmp qword ptr [rip+steps+16],0
    jne .Lgrow
    mov rdx,[rbp]
    lea rax,[r14+r15+1]
.Lfill:
    mov [rdx+rbx*8],rax
    inc rax
    inc rbx
    cmp rbx,r12
    jb .Lfill
    jmp .Lnext
.Lgrow:
    inc rbx
    mov rsi,rbx
    mov rdi,rbp
    call grow_dense
    test eax,eax
    jnz .Lbad
    mov rdx,[rbp]
    lea rax,[r14+r15]
    add rax,rbx
    mov [rdx+rbx*8-8],rax
    cmp rbx,r12
    jb .Lgrow
.Lnext:
    add rbp,32
    inc r15
    cmp r15,[rip+steps]
    jbe .Lbuffer
    test r12,r12
    jz .Ldigest
    cmp qword ptr [rip+steps],2
    jne .Ldigest
    mov rdi,[rsp]
    mov rsi,[rsp+32]
    mov edx,2
.Lpass:
    xor ecx,ecx
.Lcombine:
    mov rax,[rdi+rcx*8]
    add [rsi+rcx*8],rax
    inc rcx
    cmp rcx,r12
    jb .Lcombine
    xchg rdi,rsi
    dec edx
    jnz .Lpass
.Ldigest:
    mov rbx,rsp
.Lread:
    mov rdx,[rbx]
    xor ecx,ecx
    test r12,r12
    jz .Lmore
.Lsum:
    add r13,[rdx+rcx*8]
    inc rcx
    cmp rcx,r12
    jb .Lsum
.Lmore:
    add rbx,32
    cmp rbx,rbp
    jb .Lread
    mov rbx,rsp
.Lfree:
    mov rdi,rbx
    call free_dense
    test eax,eax
    jnz .Lbad
    add rbx,32
    cmp rbx,rbp
    jb .Lfree
    inc r14
    cmp r14,[rip+steps+8]
    jbe .Lcycle
    mov [rsp+8],r13
    mov qword ptr [rsp+24],6
    mov eax,16
    mov edi,1
    mov esi,0x5401
    lea rdx,[rsp+128]
    syscall
    xor edx,edx
    test eax,eax
    sete dl
    mov rdi,rsp
    mov esi,2
    lea rcx,[rip+.Lwrite]
    call run_print
.Lexit:
    mov edi,eax
    mov eax,60
    syscall
    ud2
.Lbad:
    mov eax,125
    jmp .Lexit
.Lwrite:
    mov eax,1
    syscall
    ret
.section .note.GNU-stack,"",@progbits
