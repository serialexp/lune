# The immutable per-script byte vector supplies only the base of each call.
# Inputs come from execve. Store an argument and a newline per result, then
# use the same validation and rendering controls for every entrant.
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
    mov r12,[rsp]
    dec r12
    cmp r12,256
    ja .Lbad
    cmp r12,[rip+bases]
    jne .Lbad
    lea r13,[rsp+16]
    sub rsp,12352
    lea r14,[rsp+64]
    lea r15,[rip+bases+8]
    xor ebx,ebx
.Lnext:
    cmp rbx,r12
    je .Lprint
    mov rdi,[r13+rbx*8]
    xor esi,esi
.Llen:
    cmp byte ptr [rdi+rsi],0
    je .Lparse
    inc rsi
    jmp .Llen
.Lparse:
    movzx edx,byte ptr [r15+rbx]
    call parse_number
    dec edx
    mov ecx,3
    cmovs edx,ecx
    mov [r14],edx
    mov [r14+8],rax
    mov dword ptr [r14+24],6
    add r14,48
    inc rbx
    jmp .Lnext
.Lprint:
    mov eax,16
    mov edi,1
    mov esi,0x5401
    mov rdx,rsp
    syscall
    xor edx,edx
    test eax,eax
    sete dl
    lea rdi,[rsp+64]
    lea rsi,[r12*2]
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
