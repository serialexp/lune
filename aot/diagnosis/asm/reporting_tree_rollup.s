.equ DEFAULT_N, 1800000
.equ MAX_N, 100000000
.equ OUTPUTS, 3
.include "process.inc"
solve:
    # Split read-only thresholds from mutable 64-bit counters. Parent is
    # exactly floor(i/2); fold eligibility and threshold into one comparison.
    sub rsp, 12288
    mov edi, 1
    mov r8d, 11
    mov r9d, 29000
.Linit:
    mov qword ptr [rsp+8*rdi], 0
    mov eax, edi
    xor edx, edx
    div r8d
    xor eax, eax
    test edx, edx
    jne .Lstore
    imul eax, edi, 127
    div r9d
    lea eax, [rdx+7000]
.Lstore:
    mov [rsp+8192+4*rdi], eax
    inc edi
    cmp edi, 1024
    jb .Linit
    mov dword ptr [rsp+8196], 36199
    xor r8d, r8d
    xor r9d, r9d
    xor edx, edx
    xor eax, eax
    test r12, r12
    jz .Lsum
.Lentry:
    add r8d, 163
    lea ecx, [r8-1023]
    test ecx, ecx
    cmovns r8d, ecx
    add r9d, 331
    lea ecx, [r9-35000]
    test ecx, ecx
    cmovns r9d, ecx
    lea edi, [r8+1]
    lea esi, [r9+1200]
.Lwalk:
    cmp esi, [rsp+8192+4*rdi]
    jbe .Lowner
    inc rdx
    shr edi, 1
    jmp .Lwalk
.Lowner:
    add [rsp+8*rdi], rsi
    cmp edi, 2
    adc eax, 0
    dec r12
    jne .Lentry
.Lsum:
    xor ecx, ecx
    mov edi, 1023
.Ldigest:
    mov rsi, [rsp+8*rdi]
    imul rsi, rdi
    add rcx, rsi
    dec edi
    jne .Ldigest
    add rsp, 12288
    ret
