# Untimed smaps_rollup diagnostic audit for reference/entry.S only.
# Samples baseline anonymous KiB, runs 16 cycles of record_retained(262144)
# sampling after every call, then runs record_churn(524288) and samples again.
.intel_syntax noprefix
.text
.globl _start
_start:
    and rsp, -16
    sub rsp, 192
    # Baseline sample
    call .Lsample

    # 16 cycles of record_retained(n=262144, seed=1..16, factor=0.125, probe=1, passes=1, flags=0)
    mov r12d, 16
.Lret_cycle:
    mov qword ptr [rsp], 262144
    mov [rsp+8], r12
    movabs rax, 0x3fc0000000000000  # 0.125
    mov [rsp+16], rax
    mov qword ptr [rsp+24], 1
    mov dword ptr [rsp+32], 1
    mov dword ptr [rsp+36], 0
    mov rdi, rsp
    lea rsi, [rsp+48]
    call record_retained
    test eax, eax
    jnz .Lbad
    call .Lsample
    dec r12d
    jnz .Lret_cycle

    # 1 call of record_churn(n=524288, seed=7, factor=0.125, mode=0)
    mov qword ptr [rsp], 524288
    mov qword ptr [rsp+8], 7
    movabs rax, 0x3fc0000000000000
    mov [rsp+16], rax
    mov dword ptr [rsp+24], 0
    mov dword ptr [rsp+28], 0
    mov rdi, rsp
    lea rsi, [rsp+48]
    call record_churn
    test eax, eax
    jnz .Lbad
    call .Lsample

    xor edi, edi
    jmp .Lexit
.Lbad:
    mov edi, 1
.Lexit:
    mov eax, 60
    syscall
    ud2

.Lsample:
    sub rsp, 4096
    mov byte ptr [rsp], 0
    mov byte ptr [rsp+4095], 0
    mov eax, 2
    lea rdi, [rip+.Lpath]
    xor esi, esi
    syscall
    test eax, eax
    js .Lbad
    mov edi, eax
    xor eax, eax
    mov rsi, rsp
    mov edx, 4096
    syscall
    test eax, eax
    jle .Lbad
    mov edx, eax
    mov eax, 3
    syscall
    mov eax, 1
    mov edi, 1
    syscall
    cmp eax, edx
    jne .Lbad
    add rsp, 4096
    ret
.section .rodata
.Lpath: .asciz "/proc/self/smaps_rollup"
.section .note.GNU-stack,"",@progbits
