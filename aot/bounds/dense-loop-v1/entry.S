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
    xor edx,edx
    xor r8d,r8d
    # Count the first side of the reflected sign boundary.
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
    vucomisd xmm5,xmm1
    seta al
    sete r10b
    xor r10b,1
    or r10b,r11b
    xor r10b,1
    or al,r10b
    movzx eax,al
    add r8d,eax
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
    # Transform to ascending unsigned order and cap quotient before +1.
    test rcx,rcx
    je .Lreturn
    xor r8d,r8d
    test rdx,rdx
    js .Lreverse
    mov r8d,1
    jmp .Lorder
.Lreverse:
    not r10
    not r11
    neg rdx
.Lorder:
    btc r10,63
    btc r11,63
    mov r9,rdx
    mov rax,r11
    sub rax,r10
    jb .Lreturn
    mov r11d,r8d
    xor edx,edx
    div r9
    dec ecx
    cmp rax,rcx
    cmovb rcx,rax
    inc ecx
    xor r8d,r8d
    test r10,r10
    js .Lcounted
    movabs rax,0x7fffffffffffffff
    sub rax,r10
    xor edx,edx
    div r9
    inc rax
    cmp rax,rcx
    cmova rax,rcx
    mov r8d,eax
.Lcounted:
    mov edx,ecx
.Lfilled:
    test edx,edx
    je .Lreturn
    mov [rsi+8],rdx
    # Each pass holds just its previous input. First five outputs per
    # segment settle all four taps, then only the slope is needed.
    movzx r11d,r11b
    imul r11d,r11d,7
    mov eax,[rdi+8]
    mov ecx,eax
    mov r9d,3
    shl r9d,cl
    vmovq xmm7,r9
    mov qword ptr [rsp-8],0
    mov qword ptr [rsp-16],0
    mov qword ptr [rsp-24],0
    mov qword ptr [rsp-32],0
    vmovq r10,xmm6
    xor ecx,ecx
    xor r9d,r9d
    test r8d,r8d
    jne .Lsegment
    jmp .Lswitch
.Lsegment:
    # Seed up to five outputs before using the settled affine recurrence.
    mov eax,ecx
    add eax,5
    cmp eax,r8d
    cmova eax,r8d
    mov [rsp-40],eax
.Ledge:
    inc ecx
    lea eax,[rcx+rcx*2]
    add eax,r11d
    add eax,[rsi+16]
    mov [rsp-48],rcx
    xor ecx,ecx
.Ltap:
    vmovq xmm5,rdx
    mov rdx,rax
    add rax,[rsp+rcx*8-32]
    mov [rsp+rcx*8-32],rdx
    vmovq rdx,xmm5
    inc ecx
    add rax,rcx
    cmp ecx,[rdi+8]
    jb .Ltap
    mov rcx,[rsp-48]
    mov [r10+rcx*8-8],rax
    add r9,rax
    cmp ecx,[rsp-40]
    jb .Ledge
    cmp ecx,r8d
    je .Lnext
    # Advance state by the same number of affine increments at each stage.
    mov [rsp-48],rcx
    mov [rsp-56],rax
    mov eax,r8d
    sub eax,ecx
    lea eax,[rax+rax*2]
    add [rsp-32],rax
    add rax,rax
    add [rsp-24],rax
    add rax,rax
    add [rsp-16],rax
    add rax,rax
    add [rsp-8],rax
    mov rax,[rsp-56]
    # Sum the skipped ramp exactly: t*last + t*(t+1)/2*slope.
    mov [rsp-64],rdx
    mov edx,r8d
    sub edx,ecx
    imul rax,rdx
    add r9,rax
    lea eax,[rdx+1]
    imul rax,rdx
    shr rax,1
    vmovq rdx,xmm7
    imul rax,rdx
    add r9,rax
    mov rax,[rsp-56]
    add rax,rdx
    mov [rsp-72],r8
    sub r8d,ecx
    cmp r8d,16
    jb .Ltail
    vpbroadcastq ymm4,xmm7
    vpbroadcastq ymm0,qword ptr [rsp-56]
    vpmuludq ymm5,ymm4,[rip+.Llanes]
    vpaddq ymm0,ymm0,ymm5
    vpsllq ymm5,ymm4,2
    vpaddq ymm1,ymm0,ymm5
    vpaddq ymm2,ymm1,ymm5
    vpaddq ymm3,ymm2,ymm5
    vpsllq ymm4,ymm4,4
    lea rax,[r10+8*rcx]
    mov edx,r8d
    shr edx,4
    .p2align 5
.Ltile:
    vmovdqu [rax],ymm0
    vmovdqu [rax+32],ymm1
    vmovdqu [rax+64],ymm2
    vmovdqu [rax+96],ymm3
    vpaddq ymm0,ymm0,ymm4
    vpaddq ymm1,ymm1,ymm4
    vpaddq ymm2,ymm2,ymm4
    vpaddq ymm3,ymm3,ymm4
    add rax,128
    dec edx
    jne .Ltile
    vmovq rax,xmm0
    vmovq rdx,xmm7
    mov ecx,[rsp-72]
    and r8d,15
    sub ecx,r8d
    test r8d,r8d
    je .Lrestore
.Ltail:
    mov [r10+rcx*8],rax
    add rax,rdx
    inc ecx
    dec r8d
    jne .Ltail
.Lrestore:
    mov edx,[rsp-64]
    mov r8d,[rsp-72]
.Lnext:
    cmp ecx,edx
    je .Ldone
.Lswitch:
    mov r8d,edx
    neg r11d
    add r11d,7
    jmp .Lsegment
.Ldone:
    mov [rsi+24],r9
    mov rax,[rdi+64]
    dec rax
    cmp rax,rdx
    jae .Lreturn
    mov rax,[r10+rax*8]
    mov qword ptr [rsi+32],1
    mov [rsi+40],rax
.Lreturn:
    vzeroupper
    ret
.Lerror:
    mov [rsi],rax
    jmp .Lreturn
.size dense,.-dense
.section .rodata
.p2align 3
.Llanes: .quad 1,2,3,4
.Lhigh: .quad 0x43e0000000000000
.Llow: .quad 0xc3e0000000000000
.Lsign: .quad 0x8000000000000000
.section .note.GNU-stack,"",@progbits
