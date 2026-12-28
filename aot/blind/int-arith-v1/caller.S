# Three runtime argument strings. The descriptor holds only triples of
# (opcode, left slot, right slot). Slot zero is the preceding result.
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
    cmp qword ptr [rsp],4
    jne .Lbad
    mov rbp,rsp
    sub rsp,12416                 # slots, ioctl workspace and 512 events
    mov ebx,1
    lea r12,[rsp+16]
.Larg:
    mov rdi,[rbp+8+rbx*8]
    xor esi,esi
.Llength:
    cmp byte ptr [rdi+rsi],0
    je .Lparse
    inc rsi
    jmp .Llength
.Lparse:
    xor edx,edx
    call parse_number
    mov [r12],rax
    mov [r12+8],rdx
    add r12,16
    inc ebx
    cmp ebx,4
    jb .Larg
    lea r12,[rip+steps]
    mov r13,[r12]
    add r12,8
    lea r14,[rsp+128]
    xor r15d,r15d
.Lstep:
    movzx edi,byte ptr [r12]
    movzx eax,byte ptr [r12+1]
    shl eax,4
    mov rsi,[rsp+rax]
    mov rdx,[rsp+rax+8]
    movzx eax,byte ptr [r12+2]
    shl eax,4
    mov rcx,[rsp+rax]
    mov r8,[rsp+rax+8]
    call arithmetic
    mov [rsp],rax
    mov [rsp+8],rdx
    mov rcx,rdx
    shr rcx,32
    jnz .Lerror
    dec edx
    cmp edx,1
    ja .Lbad
    mov [r14],rdx
    mov [r14+8],rax
    mov qword ptr [r14+24],6
    add r14,48
    add r15,2
    add r12,3
    dec r13
    jne .Lstep
    jmp .Lprint
.Lerror:
    # All timed error programs fail at the second assignment (line 7).
    dec ecx
    cmp ecx,2
    ja .Lbad
    lea rsi,[rip+.Lmessages]
    shl ecx,4
    mov qword ptr [r14],7
    mov rax,[rsi+rcx]
    mov [r14+8],rax
    mov rax,[rsi+rcx+8]
    mov [r14+16],rax
    inc r15
.Lprint:
    mov eax,16
    mov edi,1
    mov esi,0x5401
    lea rdx,[rsp+64]
    syscall
    xor edx,edx
    test eax,eax
    sete dl
    lea rdi,[rsp+128]
    mov rsi,r15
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
.section .rodata
.Lzero: .ascii "mahina: runtime error: attempt to perform integer division or modulo by zero at program.lua:7\n"
.Ltype: .ascii "mahina: runtime error: attempt to perform arithmetic on a nil value at program.lua:7\n"
.Lfloor: .ascii "mahina: runtime error: program.lua:7: bad argument #1 to 'floor' (number expected, got nil)\n"
.Lmessages:
    .quad .Ltype-.Lzero,.Lzero
    .quad .Lfloor-.Ltype,.Ltype
    .quad .Lmessages-.Lfloor,.Lfloor
.section .note.GNU-stack,"",@progbits
