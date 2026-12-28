.equ DEFAULT_N, 244
.equ MAX_N, 4096
.equ OUTPUTS, 2
.include "process.inc"
solve:
    xor eax, eax
    xor edx, edx
    test r12d, r12d
    jz .Ldone
    # Padded rows make the tail a full vector. Padding is never a pivot.
    lea r13d, [r12+15]
    and r13d, -16
    shl r13d, 2
    mov rsi, r13
    imul rsi, r12
    allocate
    mov r14, rax
    mov rdi, rax
    mov eax, 39
    xor ebx, ebx
    mov r8d, 65521
    mov r9d, 6
    mov r10d, 190
.Lrow:
    xor ecx, ecx
.Linit:
    imul eax, eax, 89
    add eax, 51
    xor edx, edx
    div r8d
    mov esi, edx
    mov eax, edx
    xor edx, edx
    div r9d
    mov r11d, 1000000
    cmp edx, 2
    jae .Lstore
    xor edx, edx
    div r10d
    lea r11d, [rdx+1]
.Lstore:
    mov [rdi+4*rcx], r11d
    mov eax, esi
    inc ecx
    cmp ecx, r12d
    jb .Linit
    mov dword ptr [rdi+4*rbx], 0
    add rdi, r13
    inc ebx
    cmp ebx, r12d
    jb .Lrow
    xor ebx, ebx
    mov rsi, r14
.Lpivot:
    mov rdi, r14
    mov ecx, r12d
.Lnextrow:
    mov eax, [rdi+4*rbx]
.ifndef PLAIN
    cmp eax, 1000000
    je .Lskip
.endif
    xor edx, edx
.ifdef SCALAR
.Lcell:
    mov r8d, [rsi+rdx]
    add r8d, eax
    cmp r8d, [rdi+rdx]
.ifdef PLAIN
    jae .Lkeepcell
.else
    cmova r8d, [rdi+rdx]
.endif
    mov [rdi+rdx], r8d
.Lkeepcell:
    add edx, 4
.else
    vpbroadcastd zmm0, eax
.Lcell:
    vpaddd zmm1, zmm0, [rsi+rdx]
    vpminud zmm1, zmm1, [rdi+rdx]
    vmovdqa32 [rdi+rdx], zmm1
    add edx, 64
.endif
    cmp edx, r13d
    jb .Lcell
.Lskip:
    add rdi, r13
    dec ecx
    jne .Lnextrow
    add rsi, r13
    inc ebx
    cmp ebx, r12d
    jb .Lpivot
    xor eax, eax
    xor edx, edx
    mov r8d, 2
    mov ebx, r12d
.Lsumrow:
    xor ecx, ecx
.Lsum:
    mov edi, [r14+4*rcx]
    cmp edi, 1000000
    jne .Lfinite
    inc edx
    jmp .Ladvance
.Lfinite:
    imul edi, r8d
    add rax, rdi
.Ladvance:
    inc r8d
    cmp r8d, 8
    jne .Lkeep
    mov r8d, 1
.Lkeep:
    inc ecx
    cmp ecx, r12d
    jb .Lsum
    add r14, r13
    dec ebx
    jne .Lsumrow
.Ldone:
    ret
