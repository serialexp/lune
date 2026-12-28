.intel_syntax noprefix
.text
.globl arithmetic
arithmetic:
    # edi op; rsi:edx x; rcx:r8d y. Result rax:rdx.
    cmp edi,7
    je .Lfloor
    test edx,edx
    jz .Ltype
    cmp edi,3
    je .Lneg
    test r8d,r8d
    jz .Ltype
    cmp edi,4
    je .Lpromote
    cmp edx,1
    jne .LleftFloat
    cmp r8d,1
    jne .Lpromote
    mov rax,rsi
    test edi,edi
    jz .Ladd
    cmp edi,1
    je .Lsub
    cmp edi,2
    je .Lmul
    test rcx,rcx
    jz .Lzero
    cmp rcx,-1
    je .LminusOne
    cqo
    idiv rcx
    test rdx,rdx
    jz .Lselect
    xor rsi,rcx
    jns .Lselect
    dec rax
    add rdx,rcx
.Lselect:
    cmp edi,6
    cmove rax,rdx
    mov edx,1
    ret
.LminusOne:
    neg rax
    xor edx,edx
    jmp .Lselect
.Ladd:
    add rax,rcx
    ret
.Lsub:
    sub rax,rcx
    ret
.Lmul:
    imul rax,rcx
    ret
.Lneg:
    mov rax,rsi
    cmp edx,1
    jne .Lflip
    neg rax
    ret
.Lflip:
    btc rax,63
    ret
.Lfloor:
    test edx,edx
    jz .Lbad
    mov rax,rsi
    cmp edx,1
    je .Lret
    vmovq xmm0,rsi
    vroundsd xmm0,xmm0,xmm0,1
    vcvttsd2si rax,xmm0
    movabs rcx,0x8000000000000000
    cmp rax,rcx
    jne .Lint
    vmovq rcx,xmm0
    movabs rsi,0xc3e0000000000000
    cmp rcx,rsi
    jne .Lfloat
.Lint:
    mov edx,1
.Lret:
    ret
.Lzero:
    mov edx,1
    jmp .Lerror
.Ltype:
    mov edx,2
    jmp .Lerror
.Lbad:
    mov edx,3
.Lerror:
    shl rdx,32
    xor eax,eax
    ret
.Lpromote:
    cmp edx,1
    jne .LleftFloat
    vcvtsi2sd xmm0,xmm0,rsi
    jmp .Lright
.LleftFloat:
    vmovq xmm0,rsi
.Lright:
    cmp r8d,1
    jne .LrightFloat
    vcvtsi2sd xmm1,xmm1,rcx
    jmp .Lbinary
.LrightFloat:
    vmovq xmm1,rcx
.Lbinary:
    cmp edi,4
    jae .Ldivmod
    test edi,edi
    je .Lfadd
    cmp edi,1
    je .Lfsub
    vmulsd xmm0,xmm0,xmm1
    jmp .Lfloat
.Lfadd:
    vaddsd xmm0,xmm0,xmm1
    jmp .Lfloat
.Lfsub:
    vsubsd xmm0,xmm0,xmm1
    jmp .Lfloat
.Ldivmod:
    cmp edi,6
    je .Lfmod
    vdivsd xmm0,xmm0,xmm1
    cmp edi,5
    jne .Lfloat
    vroundsd xmm0,xmm0,xmm0,1
.Lfloat:
    vmovq rax,xmm0
    mov edx,2
    ret
.Lfmod:
    # Reject NaNs before x87, whose two-NaN payload selection differs.
    vucomisd xmm0,xmm1
    jp .Lnan
    vmovq rax,xmm0
    vmovq rcx,xmm1
    lea rdx,[rcx+rcx]
    test rdx,rdx
    jz .Lnan
    lea rsi,[rax+rax]
    movabs rdi,0xffe0000000000000
    cmp rsi,rdi
    je .Lnan
    cmp rsi,rdx
    jb .Lcorrect
    # FPREM produces truncating remainders, C2 marks partial reduction.
    # Inputs and every remainder are exact in extended precision. Pop both.
    vmovsd [rsp-8],xmm1
    vmovsd [rsp-16],xmm0
    fld qword ptr [rsp-8]
    fld qword ptr [rsp-16]
.Lreduce:
    fprem
    fnstsw ax
    test ah,4
    jnz .Lreduce
    fstp qword ptr [rsp-16]
    fstp st(0)
    vmovsd xmm0,[rsp-16]
.Lcorrect:
    vmovq rax,xmm0
    test rax,rax
    jz .Lfloat
    add rax,rax
    jz .Lfloat
    vmovq rax,xmm0
    xor rax,rcx
    js .Lfadd
    jmp .Lfloat
.Lnan:
    vmulsd xmm0,xmm0,xmm1
    vdivsd xmm0,xmm0,xmm0
    jmp .Lfloat
.section .note.GNU-stack,"",@progbits
