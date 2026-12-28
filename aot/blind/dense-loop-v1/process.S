# Trusted fixed adapter: no libc, no data from the oracle. 16 binary Input records.
.intel_syntax noprefix
.global _start
.text
_start:
    mov eax,2
    lea rdi,[rip+path]
    xor esi,esi
    xor edx,edx
    syscall
    test eax,eax
    js fail
    mov edi,eax
    lea rsi,[rip+inputs]
    mov edx,1152
read_more:
    xor eax,eax
    syscall
    cmp eax,-4
    je read_more
    test eax,eax
    jle fail
    add rsi,rax
    sub rdx,rax
    jne read_more
    lea r12,[rip+inputs]
    lea r13,[rip+text]
    mov r14d,16
next:
    mov rdi,r12
    lea rsi,[rip+result]
    lea rdx,[rip+cells]
    call dense
    lea rbx,[rip+result]
    lea rsi,[rip+cells]
    mov rcx,[rbx+8]
    cmp rcx,65536
    ja fail
    xor eax,eax
    test ecx,ecx
    jz ready
weighted:
    mov rdx,[rsi+8*rcx-8]
    imul rdx,rcx
    add rax,rdx
    dec ecx
    jnz weighted
ready:
    mov [rbx+48],rax
    mov r15d,7
field:
    mov rax,[rbx]
    add rbx,8
    mov edi,10
    mov rsi,rsp
number:
    xor edx,edx
    div rdi
    add dl,48
    dec rsi
    mov [rsi],dl
    test rax,rax
    jnz number
copy:
    mov al,[rsi]
    mov [r13],al
    inc rsi
    inc r13
    cmp rsi,rsp
    jne copy
    mov byte ptr [r13],32
    inc r13
    dec r15d
    jnz field
    mov byte ptr [r13-1],10
    add r12,72
    dec r14d
    jnz next
    lea rsi,[rip+text]
    mov rdx,r13
    sub rdx,rsi
write_more:
    mov eax,1
    mov edi,1
    syscall
    cmp eax,-4
    je write_more
    test eax,eax
    jle fail
    add rsi,rax
    sub rdx,rax
    jne write_more
    xor edi,edi
    jmp exit
fail:
    mov edi,1
exit:
    mov eax,60
    syscall
.section .rodata
path: .asciz "/work/input"
.bss
.balign 32
inputs: .skip 1152
result: .skip 56
text: .skip 4096
cells: .skip 524288
.section .note.GNU-stack,"",@progbits
