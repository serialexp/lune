# Dense = {words, count, mapped bytes (kernel rounds up), spare}.
.intel_syntax noprefix
.text
.globl alloc_dense, grow_dense, free_dense
alloc_dense:
    test rsi,rsi
    jz .Lok
    mov rax,rsi
    shr rax,61
    jnz .Loverflow
    mov rdx,rdi
    mov r9,rsi
    lea rsi,[rsi*8]
    # No anonymous offset: keep descriptor and logical length on stack.
    push rdx
    push r9
    xor edi,edi
    mov edx,3
    mov r10d,34
    mov r8,-1
    xor r9d,r9d
    mov eax,9
    syscall
    pop r9
    pop rdi
    cmp rax,-4095
    jae .Loom
    mov [rdi],rax
    mov [rdi+8],r9
    mov [rdi+16],rsi
.Lok:
    xor eax,eax
    ret
.Loverflow:
    mov eax,1
    ret
.Loom:
    mov eax,2
    ret

grow_dense:
    cmp qword ptr [rdi],0
    je alloc_dense
    mov rax,rsi
    shr rax,61
    jnz .Loverflow
    mov r9,rdi
    mov r8,rsi
    mov rsi,[rdi+16]
    lea rdx,[r8*8]
    cmp rdx,rsi
    jbe .Lcount
    # Exploit existing page slack, then double, retry exact on pressure.
    lea rax,[rsi+4095]
    and rax,-4096
    cmp rdx,rax
    jbe .Lcapacity
    mov rdi,[rdi]
    add rax,rax
    cmp rax,rdx
    cmova rdx,rax
    mov r10d,1
.Lresize:
    mov eax,25
    syscall
    cmp rax,-4095
    jb .Lmoved
    lea rax,[r8*8]
    cmp rax,rdx
    je .Loom
    mov rdx,rax
    jmp .Lresize
.Lmoved:
    mov [r9],rax
    mov rax,rdx
.Lcapacity:
    mov [r9+16],rax
.Lcount:
    mov [r9+8],r8
    jmp .Lok

free_dense:
    mov rdx,rdi
    mov rdi,[rdi]
    test rdi,rdi
    jz .Lok
    mov rsi,[rdx+16]
    mov eax,11
    syscall
    test rax,rax
    jnz .Loom
    mov [rdx],rax
    mov [rdx+8],rax
    mov [rdx+16],rax
    ret
.section .note.GNU-stack,"",@progbits
