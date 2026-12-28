# Diagnostic-only, never scored. Read the private PID namespace's own
# smaps_rollup before, during and after 32 page-populating cycles.
.intel_syntax noprefix
.text
.globl _start
_start:
    sub rsp,32
    pxor xmm0,xmm0
    movaps [rsp],xmm0
    movaps [rsp+16],xmm0
    mov r12d,32
    call .Lsample
.Lcycle:
    mov rdi,rsp
    mov esi,65536
    call alloc_dense
    test eax,eax
    jnz .Lbad
    mov rdi,[rsp]
    mov ecx,65536
    mov rax,r12
    rep stosq
    call .Lsample
    mov rdi,rsp
    call free_dense
    test eax,eax
    jnz .Lbad
    call .Lsample
    dec r12d
    jnz .Lcycle
    xor edi,edi
    jmp .Lexit
.Lbad:
    mov edi,1
.Lexit:
    mov eax,60
    syscall
    ud2
.Lsample:
    sub rsp,4096
    # Fault in the entire sample buffer before reading the baseline.
    mov byte ptr [rsp],0
    mov byte ptr [rsp+4095],0
    mov eax,2
    lea rdi,[rip+.Lpath]
    xor esi,esi
    syscall
    test eax,eax
    js .Lbad
    mov edi,eax
    xor eax,eax
    mov rsi,rsp
    mov edx,4096
    syscall
    test eax,eax
    jle .Lbad
    mov edx,eax
    mov eax,3
    syscall
    mov eax,1
    mov edi,1
    syscall
    cmp eax,edx
    jne .Lbad
    add rsp,4096
    ret
.section .rodata
.Lpath: .asciz "/proc/self/smaps_rollup"
.section .note.GNU-stack,"",@progbits
