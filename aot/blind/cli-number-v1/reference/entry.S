.intel_syntax noprefix
.text
.globl parse_number
parse_number:
    test rsi,rsi
    jz .Lnil
    add rsi,rdi
.Lleft:
    movzx ecx,byte ptr [rdi]
    cmp ecx,32
    je .Lskip
    sub ecx,9
    cmp ecx,4
    ja .Lright
.Lskip:
    inc rdi
    cmp rdi,rsi
    jb .Lleft
.Lnil:
    xor eax,eax
    xor edx,edx
    ret
.Lright:
    movzx ecx,byte ptr [rsi-1]
    cmp ecx,32
    je .Ltrim
    sub ecx,9
    cmp ecx,4
    ja .Lsign
.Ltrim:
    dec rsi
    jmp .Lright
.Lsign:
    xor r8d,r8d
    cmp byte ptr [rdi],45
    sete r8b
    je .Lsigned
    cmp byte ptr [rdi],43
    jne .Lradix
.Lsigned:
    inc rdi
    cmp rdi,rsi
    je .Lnil
.Lradix:
    xor eax,eax
    mov edx,edx                 # unsigned int: high half unspecified
    test edx,edx
    jnz .Lbase
    lea r9,[rdi+1]
    cmp r9,rsi
    je .Ldecimal
    movzx ecx,word ptr [rdi]
    or ecx,0x2000
    cmp ecx,0x7830
    jne .Ldecimal
    add rdi,2
    cmp rdi,rsi
    je .Lnil
    mov edx,16
    mov r9,rdi
    jmp .Lwrap
.Lbase:
    xor r9d,r9d
.Lwrap:
    movzx ecx,byte ptr [rdi]
    sub ecx,48
    cmp ecx,9
    jbe .Ldigit
    add ecx,48
    or ecx,32
    sub ecx,97
    cmp ecx,25
    ja .LmaybeHex
    add ecx,10
.Ldigit:
    cmp ecx,edx
    jae .LmaybeHex
    imul rax,rdx
    add rax,rcx
    inc rdi
    cmp rdi,rsi
    jb .Lwrap
.Lint:
    mov edx,1
    test r8d,r8d
    jz .Lret
    neg rax
.Lret:
    ret
.LmaybeHex:
    test r9,r9
    jz .Lnil
    jmp .Lfloat
.Ldecimal:
    mov r9,rdi
    mov edx,10
    movabs r10,922337203685477580
.LintLoop:
    movzx ecx,byte ptr [rdi]
    sub ecx,48
    cmp ecx,9
    ja .Lfloat
    cmp rax,r10
    ja .Lfloat
    lea rax,[rax+rax*4]
    lea rax,[rcx+rax*2]
    inc rdi
    cmp rdi,rsi
    jb .LintLoop
    movabs r10,0x7fffffffffffffff
    add r10,r8
    cmp rax,r10
    jbe .Lint

# Two length-prefixed little-endian bignums, 48 limbs each. Exact value
# before truncation is (N / D) * 2^scale. Keep 800 significant decimal
# digits (all binary64 midpoints terminate by 768) or 16 hex digits.
.Lfloat:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp,824
    mov rbp,rsp
    lea r12,[rsp+392]
    shl r8,63
    mov [rsp+784],r8
    mov [rsp+808],r9
    mov dword ptr [rsp+804],19
.Lrestart:
    mov dword ptr [rsp+792],0  # sticky
    mov dword ptr [rsp+796],0  # point
    mov dword ptr [rsp+800],0  # any digit
    mov r13,r9
    mov r14,rsi
    mov ebx,edx
    mov [rsp+816],edx
    xor r15d,r15d             # radix exponent
    xor r11d,r11d             # significant digits
    mov qword ptr [rbp],1
    mov qword ptr [rbp+8],0
    mov qword ptr [r12],1
    mov qword ptr [r12+8],1
.Lscan:
    cmp r13,r14
    je .Lconvert
    movzx ecx,byte ptr [r13]
    cmp ecx,46
    jne .Lmant
    bts dword ptr [rsp+796],0
    jc .Linvalid
    jmp .Ladvance
.Lmant:
    sub ecx,48
    cmp ecx,9
    jbe .Laccept
    cmp ebx,16
    jne .Lexp
    add ecx,48
    or ecx,32
    sub ecx,97
    cmp ecx,5
    ja .Lexp
    add ecx,10
.Laccept:
    mov dword ptr [rsp+800],1
    sub r15d,[rsp+796]
    mov eax,r11d
    or eax,ecx
    jz .Ladvance
    cmp r11d,[rsp+804]
    je .Ltail
    cmp ebx,16
    jne .Lkeep
    cmp r11d,16
    je .Ltail
.Lkeep:
    inc r11d
    mov rdi,rbp
    mov esi,ebx
    call .LmulAdd
.Ladvance:
    inc r13
    jmp .Lscan
.Ltail:
    inc r15d
    or [rsp+792],ecx
    inc r13
    # Once full, consume consecutive digits without touching either big integer.
    cmp ebx,10
    jne .Lscan
    mov r8,r13
    xor r9d,r9d
.Lsuffix:
    lea rax,[r13+16]
    cmp rax,r14
    ja .LsuffixEnd
    vmovdqu xmm0,[r13]
    vpsubb xmm0,xmm0,[rip+.Lascii]
    vpsubusb xmm1,xmm0,[rip+.Lnine]
    vptest xmm1,xmm1
    jnz .LsuffixEnd
    vptest xmm0,xmm0
    setnz al
    or r9b,al
    add r13,16
    jmp .Lsuffix
.LsuffixEnd:
    or [rsp+792],r9d
    cmp dword ptr [rsp+796],0
    jne .Lscan
    add r15d,r13d
    sub r15d,r8d
    jmp .Lscan
.Lexp:
    movzx eax,byte ptr [r13]
    or eax,32
    cmp ebx,16
    jne .Lexp10
    cmp eax,112
    jne .Linvalid
    jmp .LexSign
.Lexp10:
    cmp eax,101
    jne .Linvalid
.LexSign:
    inc r13
    cmp r13,r14
    je .Linvalid
    xor r8d,r8d
    cmp byte ptr [r13],45
    sete r8b
    je .Lplus
    cmp byte ptr [r13],43
    jne .LexpStart
.Lplus:
    inc r13
    cmp r13,r14
    je .Linvalid
.LexpStart:
    xor eax,eax
.LexpLoop:
    movzx ecx,byte ptr [r13]
    sub ecx,48
    cmp ecx,9
    ja .Linvalid
    cmp eax,1000000
    jae .LexpNext
    lea eax,[rax+rax*4]
    lea eax,[rcx+rax*2]
.LexpNext:
    inc r13
    cmp r13,r14
    jb .LexpLoop
    test r8d,r8d
    jz .LexpDone
    neg eax
.LexpDone:
    cmp ebx,16
    jne .LaddExp
    lea r15d,[rax+r15*4]
    jmp .Lnormalize
.LaddExp:
    add r15d,eax
.Lconvert:
    cmp ebx,16
    jne .LdecScale
    shl r15d,2
    jmp .Lnormalize
.LdecScale:
    test r11d,r11d
    jz .Lnormalize
    lea eax,[r15+r11]
    cmp eax,309
    jg .Linf
    cmp eax,-323
    jl .Lzero
    cmp r11d,15
    ja .Lfives
    mov eax,r15d
    cdq
    xor eax,edx
    sub eax,edx
    cmp eax,22
    ja .Lfives
    lea rcx,[rip+.Ltens]
    cvtsi2sd xmm0,qword ptr [rbp+8]
    test edx,edx
    jnz .Ldiv
    mulsd xmm0,[rcx+rax*8]
    jmp .Lfast
.Ldiv:
    divsd xmm0,[rcx+rax*8]
.Lfast:
    movq rax,xmm0
    jmp .Lresult
.Lfives:
    mov rdi,rbp
    mov ebx,r15d
    test ebx,ebx
    jns .Lpow
    mov rdi,r12
    neg ebx
.Lpow:
    cmp ebx,27
    jb .Lrest
    movabs rsi,7450580596923828125
    xor ecx,ecx
    call .LmulAdd
    sub ebx,27
    jmp .Lpow
.Lrest:
    mov esi,1
    test ebx,ebx
    jz .Lnormalize
.Lfive:
    lea rsi,[rsi+4*rsi]
    dec ebx
    jnz .Lfive
    xor ecx,ecx
    call .LmulAdd
.Lnormalize:
    cmp dword ptr [rsp+800],0
    je .Linvalid
    test r11d,r11d
    jz .Lzero
    mov rdi,rbp
    call .Lbits
    mov ebx,eax
    mov rdi,r12
    call .Lbits
    sub ebx,eax
    add r15d,ebx
    # A lower endpoint just below the half-subnormal needs full precision.
    cmp r15d,-1075
    jg .Lalign
    cmp dword ptr [rsp+792],0
    je .Lalign
    cmp dword ptr [rsp+816],10
    jne .Lalign
    cmp dword ptr [rsp+804],19
    je .Lretry
.Lalign:
    test ebx,ebx
    jns .Lshift
    mov rdi,rbp
    neg ebx
.Lshift:
    cmp ebx,63
    jb .Lpartial
    movabs rsi,0x8000000000000000
    xor ecx,ecx
    call .LmulAdd
    sub ebx,63
    jmp .Lshift
.Lpartial:
    mov esi,1
    mov ecx,ebx
    shl rsi,cl
    xor ecx,ecx
    call .LmulAdd
    call .Lcmp
    jae .Lquotient
    mov rdi,rbp
    mov esi,2
    xor ecx,ecx
    call .LmulAdd
    dec r15d
.Lquotient:
    cmp r15d,1023
    jg .Linf
    cmp r15d,-1075
    jl .Lzero
    lea ebx,[r15+1075]
    mov eax,53
    cmp ebx,eax
    cmova ebx,eax
    xor r13d,r13d
    test ebx,ebx
    jz .Lround
.Lbit:
    add r13,r13
    call .Lcmp
    jb .Ldouble
    inc r13
    mov r8,[rbp]
    mov r9,[r12]
    xor ecx,ecx
.Lsub:
    mov rax,[r12+rcx*8+8]
    sbb [rbp+rcx*8+8],rax
    inc rcx
    dec r9
    jnz .Lsub
    jnc .Lshrink
    dec qword ptr [rbp+rcx*8+8]
.Lshrink:
    cmp r8,1
    je .Ldouble
    cmp qword ptr [rbp+r8*8],0
    jne .Ldouble
    dec r8
    mov [rbp],r8
    jmp .Lshrink
.Ldouble:
    mov rdi,rbp
    mov esi,2
    xor ecx,ecx
    call .LmulAdd
    dec ebx
    jnz .Lbit
.Lround:
    call .Lcmp
    jb .Lbelow
    ja .Lup
    test r13b,1
    jnz .Lup
    cmp dword ptr [rsp+792],0
    je .Lpack
    jmp .Lup
.Lbelow:
    cmp dword ptr [rsp+792],0
    je .Lpack
    cmp dword ptr [rsp+816],10
    jne .Lpack
    cmp dword ptr [rsp+804],19
    jne .Lpack
    # Truncating after 19 significant decimal digits loses < 1e-18 relative,
    # i.e. < 2^54 / 1e18 < 1/32 in half-ULP units. Only a remainder in
    # [31/32,1) can cross the midpoint. Compare 32*N with 31*D exactly.
    mov rdi,rbp
    mov esi,32
    xor ecx,ecx
    call .LmulAdd
    mov rdi,r12
    mov esi,31
    xor ecx,ecx
    call .LmulAdd
    call .Lcmp
    jb .Lpack
.Lretry:
    mov r9,[rsp+808]
    mov edx,10
    mov rsi,r14
    mov dword ptr [rsp+804],800
    jmp .Lrestart
.Lup:
    inc r13
.Lpack:
    xor eax,eax
    add r15d,1022
    cmovg eax,r15d
    shl rax,52
    add rax,r13
    jmp .Lresult
.Linf:
    movabs rax,0x7ff0000000000000
    jmp .Lresult
.Lzero:
    xor eax,eax
.Lresult:
    or rax,[rsp+784]
    mov edx,2
    jmp .Ldone
.Linvalid:
    xor eax,eax
    xor edx,edx
.Ldone:
    add rsp,824
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# Private helpers preserve rdi, rsi, r11 and nonvolatile registers.
.LmulAdd:
    mov r8,[rdi]
    xor r9d,r9d
.Llimb:
    mov rax,[rdi+r9*8+8]
    mul rsi
    add rax,rcx
    adc rdx,0
    mov [rdi+r9*8+8],rax
    mov rcx,rdx
    inc r9
    cmp r9,r8
    jb .Llimb
    test rcx,rcx
    jz .LretBig
    mov [rdi+r8*8+8],rcx
    inc qword ptr [rdi]
.LretBig:
    ret
.Lbits:
    mov rax,[rdi]
    lzcnt rcx,[rdi+rax*8]
    shl eax,6
    sub eax,ecx
    ret
.Lcmp:
    mov rcx,[rbp]
    cmp rcx,[r12]
    jne .LretBig
.Lhigh:
    mov rax,[rbp+rcx*8]
    cmp rax,[r12+rcx*8]
    jne .LretBig
    dec rcx
    jnz .Lhigh
    ret
.section .rodata
.balign 8
.Lascii: .fill 16,1,48
.Lnine: .fill 16,1,9
.Ltens:
    .double 1e0,1e1,1e2,1e3,1e4,1e5,1e6,1e7,1e8,1e9,1e10,1e11
    .double 1e12,1e13,1e14,1e15,1e16,1e17,1e18,1e19,1e20,1e21,1e22
.section .note.GNU-stack,"",@progbits
