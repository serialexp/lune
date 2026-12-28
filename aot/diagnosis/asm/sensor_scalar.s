.equ DEFAULT_N, 1234200
.equ MAX_N, 1000000000
.equ OUTPUTS, 2
.include "process.inc"
solve:
    # Same recurrences, paired taps and biased reciprocal as the vector loop.
    xor r13d, r13d
    xor r14d, r14d
    xor r15d, r15d
    xor ebx, ebx
    xor ebp, ebp
    xor r8d, r8d
    xor r9d, r9d
    xor r10d, r10d
    xor r11d, r11d
    xor edi, edi
    xor esi, esi
    mov dword ptr [rsp-8], 0
    test r12, r12
    jz .Ldone
.Lsample:
    add r13d, 18
    lea eax, [r13-53]
    test eax, eax
    cmovns r13d, eax
    inc r14d
    cmp r14d, 29
    jne .Lprev
    xor r14d, r14d
    inc r15d
    cmp r15d, 117
    jne .Lprev
    xor r15d, r15d
.Lprev:
    lea ecx, [r13+r15]
    inc ebx
    cmp ebx, 23
    jne .Lfilter
    xor ebx, ebx
    add ecx, 80
.Lfilter:
    lea eax, [rcx+r11]
    add eax, eax
    imul edx, r8d, 7
    sub edx, eax
    lea eax, [rdi+r10]
    lea eax, [rax+2*rax]
    add edx, eax
    lea eax, [rsi+r9]
    imul eax, eax, 6
    lea eax, [rax+rdx+2100]
    imul eax, eax, 49933
    shr eax, 20
    lea edx, [rcx+100]
    sub edx, eax
    cmp edx, 56
    setge al
    movzx eax, al
    add dword ptr [rsp-8], eax
    imul edx, edx
    add rbp, rdx
    mov r11d, r10d
    mov r10d, r9d
    mov r9d, r8d
    mov r8d, esi
    mov esi, edi
    mov edi, ecx
    dec r12
    jne .Lsample
.Ldone:
    mov rax, rbp
    mov edx, [rsp-8]
    ret
