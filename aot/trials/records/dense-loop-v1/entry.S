# SysV leaf. Fixed frame until both checked extent and numeric validation pass.
.intel_syntax noprefix
.text
.p2align 6
.globl dense
.type dense,@function
dense:
    vmovq xmm6,rdx
    vpxor xmm0,xmm0,xmm0
    vmovdqu [rsi],ymm0
    vmovdqu [rsi+32],xmm0
    mov rcx,[rdi]
    mov eax,5
    mov rdx,rcx
    shr rdx,60
    jne .Lerror
    inc eax
    cmp rcx,65536
    ja .Lerror
    mov eax,1
    mov r8,[rdi+24]
    cmp r8,1
    ja .Lerror
    inc eax
    mov r9,[rdi+40]
    cmp r9,1
    ja .Lerror
    inc eax
    mov r10,[rdi+56]
    cmp r10,1
    ja .Lerror
    inc eax
    mov rdx,[rdi+48]
    test r10,r10
    je .Lintstep
    add rdx,rdx
    je .Lerror
    vmovq xmm2,[rdi+48]
    jmp .Lfloat
.Lintstep:
    test rdx,rdx
    je .Lerror
    test r8,r8
    je .Linteger
    vcvtsi2sd xmm2,xmm0,rdx
.Lfloat:
    mov qword ptr [rsi+16],1
    vmovq xmm1,[rdi+16]
    test r8,r8
    jne .Lfloatlimit
    vcvtsi2sd xmm1,xmm0,qword ptr [rdi+16]
.Lfloatlimit:
    vmovq xmm3,[rdi+32]
    vucomisd xmm2,xmm0
    seta r11b
    test r9,r9
    jne .Lfloatready
    # Convert integer boundary once. If rounded toward the excluded side,
    # turn <= into < (>= into >) instead of changing the FP environment.
    mov rax,[rdi+32]
    vcvtsi2sd xmm3,xmm0,rax
    vcvttsd2si rdx,xmm3
    cmp rax,rdx
    je .Lfloatready
    # +2^63 converts back to INT_MIN, above every signed integer.
    cmp rdx,1
    jno .Lordinary
    test rax,rax
    jns .Lroundedup
.Lordinary:
    cmp rdx,rax
    jg .Lroundedup
    xor r11b,1
    mov r9b,r11b
    xor r11b,1
    jmp .LallocateFloat
.Lroundedup:
    mov r9b,r11b
    jmp .LallocateFloat
.Lfloatready:
    xor r9d,r9d
.LallocateFloat:
    test rcx,rcx
    je .Lreturn
    mov rax,rcx
    shl rax,3
    sub rsp,rax
    mov r8,rsp
    vmovq xmm7,rax
    test byte ptr [rdi+8],1
    jne 1f
    vmovq r8,xmm6
1:
    xor edx,edx
    # Orient comparisons once by negating both operands for descending.
    test r11b,r11b
    jne .Lftest
    vmovq xmm4,[rip+.Lsign]
    vxorpd xmm1,xmm1,xmm4
    vxorpd xmm3,xmm3,xmm4
    vxorpd xmm2,xmm2,xmm4
.Lftest:
    vucomisd xmm3,xmm1
    jb .Lfilled
    jne .Lfbody
    test r9b,r9b
    jne .Lfilled
.Lfbody:
    vxorpd xmm5,xmm5,xmm5
    test r11b,r11b
    jne .Lfasc
    vucomisd xmm1,xmm5
    jmp .Lfvalue
.Lfasc:
    vucomisd xmm5,xmm1
.Lfvalue:
    seta al
    movzx eax,al
    imul eax,eax,7
    lea r10,[rdx+2*rdx+4]
    add rax,r10
    mov [r8+8*rdx],rax
    inc edx
    vaddsd xmm1,xmm1,xmm2
    cmp edx,ecx
    jb .Lftest
    jmp .Lfilled
.Linteger:
    mov r10,[rdi+16]
    mov r11,[rdi+32]
    test r9,r9
    je .Liready
    vmovq xmm3,r11
    vucomisd xmm3,[rip+.Lhigh]
    jp .Lreturn
    jae .Lhighlimit
    vucomisd xmm3,[rip+.Llow]
    jb .Llowlimit
    test rdx,rdx
    js .Lceil
    vroundsd xmm3,xmm3,xmm3,1
    jmp .Lconvert
.Lceil:
    vroundsd xmm3,xmm3,xmm3,2
.Lconvert:
    vcvttsd2si r11,xmm3
    jmp .Liready
.Lhighlimit:
    test rdx,rdx
    js .Lreturn
    movabs r11,0x7fffffffffffffff
    jmp .Liready
.Llowlimit:
    test rdx,rdx
    jns .Lreturn
    movabs r11,0x8000000000000000
.Liready:
    test rcx,rcx
    je .Lreturn
    mov rax,rcx
    shl rax,3
    sub rsp,rax
    mov r8,rsp
    vmovq xmm7,rax
    test byte ptr [rdi+8],1
    jne 1f
    vmovq r8,xmm6
1:
    mov r9,rdx
    xor edx,edx
    test r9,r9
    js .Ldescending
.macro fill direction,stop
.L\direction:
    cmp r10,r11
    \stop .Lfilled
    mov rax,r10
    sar rax,63
    and eax,7
    lea rax,[rax+rdx+3]
    lea rax,[rax+2*rdx]
    mov [r8+8*rdx],rax
    inc edx
    add r10,r9
    jo .Lfilled
    cmp edx,ecx
    jb .L\direction
    jmp .Lfilled
.endm
    fill ascending,jg
    fill descending,jl
.Lfilled:
    mov [rsi+8],rdx
    test edx,edx
    je .Lrestore
    mov r9,r8
    mov r10,rsp
    cmp r9,r10
    jne 1f
    vmovq r10,xmm6
1:
    xor ecx,ecx
.Lpass:
    inc ecx
    mov rax,[r9]
    add rax,rcx
    mov [r10],rax
    vmovq xmm0,rcx
    vpbroadcastq ymm0,xmm0
    mov eax,1
    lea r11,[rdx-3]
    cmp edx,5
    jb .Ltail
.Lblock:
    vmovdqu ymm1,[r9+8*rax-8]
    vpaddq ymm1,ymm1,[r9+8*rax]
    vpaddq ymm1,ymm1,ymm0
    vmovdqu [r10+8*rax],ymm1
    add eax,4
    cmp eax,r11d
    jb .Lblock
.Ltail:
    cmp eax,edx
    jae .Lswap
    mov r11,[r9+8*rax-8]
    add r11,[r9+8*rax]
    add r11,rcx
    mov [r10+8*rax],r11
    inc eax
    jmp .Ltail
.Lswap:
    xchg r9,r10
    cmp rcx,[rdi+8]
    jb .Lpass
    mov rax,[rdi+64]
    dec rax
    cmp rax,rdx
    jae .Lsum
    mov rax,[r9+8*rax]
    mov qword ptr [rsi+32],1
    mov [rsi+40],rax
.Lsum:
    xor eax,eax
    xor ecx,ecx
    cmp edx,4
    jb .Lacc
    vpxor ymm0,ymm0,ymm0
    lea r11d,[rdx-3]
.Lsum4:
    vpaddq ymm0,ymm0,[r9+8*rcx]
    add ecx,4
    cmp ecx,r11d
    jb .Lsum4
    vextracti128 xmm1,ymm0,1
    vpaddq xmm0,xmm0,xmm1
    vpsrldq xmm1,xmm0,8
    vpaddq xmm0,xmm0,xmm1
    vmovq rax,xmm0
    cmp ecx,edx
    je .Lpublish
.Lacc:
    add rax,[r9+8*rcx]
    inc ecx
    cmp ecx,edx
    jb .Lacc
.Lpublish:
    mov [rsi+24],rax
.Lrestore:
    vmovq rcx,xmm7
    add rsp,rcx
.Lreturn:
    vzeroupper
    ret
.Lerror:
    mov [rsi],rax
    jmp .Lreturn
.size dense,.-dense
.section .rodata
.p2align 3
.Lhigh: .quad 0x43e0000000000000
.Llow: .quad 0xc3e0000000000000
.Lsign: .quad 0x8000000000000000
.section .note.GNU-stack,"",@progbits
