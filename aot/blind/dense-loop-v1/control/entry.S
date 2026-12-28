# Trusted independent scalar control. Convert integer inputs exactly in x87
# extended, spill each FP induction step to binary64. Not a scored entrant.
.intel_syntax noprefix
.text
.globl dense
.type dense,@function
dense:
    mov r8,rdx
    xor eax,eax
    mov [rsi],rax
    mov [rsi+8],rax
    mov [rsi+16],rax
    mov [rsi+24],rax
    mov [rsi+32],rax
    mov [rsi+40],rax
    mov rcx,[rdi]
    mov eax,5
    mov rdx,rcx
    shr rdx,60
    jnz .Lerror
    inc eax
    cmp rcx,65536
    ja .Lerror
    mov eax,1
    cmp qword ptr [rdi+24],1
    ja .Lerror
    inc eax
    cmp qword ptr [rdi+40],1
    ja .Lerror
    inc eax
    cmp qword ptr [rdi+56],1
    ja .Lerror
    inc eax
    mov r10,[rdi+48]
    mov r11,[rdi+56]
    mov ecx,r11d
    mov rdx,r10
    shl rdx,cl
    test rdx,rdx
    jz .Lerror
    or r11,[rdi+24]
    mov [rsi+16],r11
    mov rax,[rdi+16]
    mov [rsp-8],rax
    mov [rsp-16],r10
    test r11,r11
    jz .Lready
    cmp qword ptr [rdi+24],0
    jne .Lstep
    fild qword ptr [rdi+16]
    fstp qword ptr [rsp-8]
.Lstep:
    cmp qword ptr [rdi+56],0
    jne .Lready
    fild qword ptr [rdi+48]
    fstp qword ptr [rsp-16]
.Lready:
    xor ecx,ecx
    cmp qword ptr [rdi+40],0
    jne .Lfbound
    fild qword ptr [rdi+32]
    jmp .Lloop
.Lfbound:
    fld qword ptr [rdi+32]
.Lloop:
    cmp rcx,[rdi]
    jae .Lend
    test r11,r11
    jnz .Lfloat
    fild qword ptr [rsp-8]
    test r10,r10
    jg .Lup
    jmp .Ldown
.Lfloat:
    fld qword ptr [rsp-8]
    movsd xmm0,[rsp-16]
    xorpd xmm1,xmm1
    ucomisd xmm0,xmm1
    ja .Lup
.Ldown:
    fucomi st,st(1)
    jb .Lpop
    jmp .Lbody
.Lup:
    fucomi st,st(1)
    jp .Lpop
    ja .Lpop
.Lbody:
    fldz
    fucomip st,st(1)
    fstp st(0)
    seta al
    movzx eax,al
    imul eax,eax,7
    add rax,r11
    lea rdx,[rcx+2*rcx+3]
    add rax,rdx
    mov [r8+8*rcx],rax
    inc rcx
    test r11,r11
    jnz .Laddfp
    add [rsp-8],r10
    jno .Lloop
    jmp .Lend
.Laddfp:
    movsd xmm0,[rsp-8]
    addsd xmm0,[rsp-16]
    movsd [rsp-8],xmm0
    jmp .Lloop
.Lpop:
    fstp st(0)
.Lend:
    fstp st(0)
    mov [rsi+8],rcx
    test ecx,ecx
    jz .Lret
    mov r9d,1
.Lpass:
    mov rdx,rcx
.Lback:
    dec rdx
    add [r8+8*rdx],r9
    test rdx,rdx
    jz .Lnext
    mov rax,[r8+8*rdx-8]
    add [r8+8*rdx],rax
    jmp .Lback
.Lnext:
    inc r9d
    cmp r9,[rdi+8]
    jbe .Lpass
    mov r9,[rdi+64]
.Lsum:
    mov rax,[r8+8*rcx-8]
    add [rsi+24],rax
    cmp r9,rcx
    jne .Lskip
    mov qword ptr [rsi+32],1
    mov [rsi+40],rax
.Lskip:
    dec ecx
    jnz .Lsum
.Lret:
    ret
.Lerror:
    mov [rsi],rax
    ret
.size dense,.-dense
.section .note.GNU-stack,"",@progbits
