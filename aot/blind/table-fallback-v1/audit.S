# Trusted same-process audit adapter for repeated calls and injected failures.
.intel_syntax noprefix
.text
.globl _start
_start:
    cmp qword ptr [rsp], 2
    jne .Lfail
    mov rax, [rsp+16]
    movzx ebp, byte ptr [rax]
    sub rsp, 4384
    and rsp, -16
    xor eax, eax
    mov rdi, rsp
    mov ecx, 548
    rep stosq
    # Pre-touch candidate stack pages so smaps_rollup snapshots isolate leaks.
    lea rax, [rsp-4096]
    mov ecx, 8
.Lwarm_stack:
    mov byte ptr [rax], 0
    sub rax, 4096
    loop .Lwarm_stack
    mov dword ptr [rsp+16], 39215
    mov r12d, 1
    xor r15d, r15d               # expected status
    cmp bpl, 's'
    je .Lsmall
    cmp bpl, 'l'
    je .Llow
    cmp bpl, 'h'
    je .Lhigh
    cmp bpl, 'e'
    je .Lerrors
    cmp bpl, 'n'
    je .Lowner_error
    cmp bpl, 'o'
    je .Loom
    cmp bpl, 'p'
    je .Lowner_oom
    cmp bpl, 'd'
    je .Ldynamic_oom
    cmp bpl, 'x'
    je .Ldynamic_max
    cmp bpl, 'a'
    je .Lscratch_low
    cmp bpl, 'b'
    je .Lscratch_high
    jmp .Lfail
.Lsmall:
    mov dword ptr [rsp], 512
    mov dword ptr [rsp+4], 16
    mov dword ptr [rsp+8], 3
    mov dword ptr [rsp+12], 12
    jmp .Lmeasure
.Lscratch_low:
    mov dword ptr [rsp], 1
    jmp .Lscratch
.Lscratch_high:
    mov dword ptr [rsp], 8192
.Lscratch:
    mov dword ptr [rsp+4], 128
    jmp .Lmeasure
.Llow:
    mov dword ptr [rsp], 1
    jmp .Lowners
.Lhigh:
    mov dword ptr [rsp], 128
.Lowners:
    mov dword ptr [rsp+4], 17
    mov dword ptr [rsp+8], 512
    jmp .Lmeasure
.Lowner_error:
    mov dword ptr [rsp], 3
    mov dword ptr [rsp+4], 32
    mov dword ptr [rsp+8], 512
    mov dword ptr [rsp+20], 2
    mov r15d, 2
    jmp .Lmeasure
.Lerrors:
    mov dword ptr [rsp+12], 8193
    mov dword ptr [rsp+20], 3
    mov r15d, 1
    mov r12d, 32
    jmp .Lmeasure
.Loom:
    mov dword ptr [rsp+12], 16384
    mov r15d, 4
    jmp .Lmeasure
.Lowner_oom:
    mov dword ptr [rsp], 3
    mov dword ptr [rsp+4], 17
    mov dword ptr [rsp+8], 512
    mov r15d, 4
    jmp .Lmeasure
.Ldynamic_oom:
    mov r12d, 6144
    mov r15d, 4
    jmp .Ldynamic
.Ldynamic_max:
    mov r12d, 524288
.Ldynamic:
    call .Lsample
    lea rbx, [rip+.Lops]
    lea r14, [rip+.Lobservations]
    xor ecx, ecx
.Lprepare_ops:
    mov dword ptr [rbx+4], 1
    mov [rbx+8], rcx
    mov qword ptr [rbx+16], 1
    mov [rbx+24], rcx
    mov qword ptr [rbx+32], 1
    mov qword ptr [r14], -1
    mov qword ptr [r14+8], -1
    mov qword ptr [r14+16], -1
    add rbx, 40
    add r14, 24
    inc ecx
    cmp ecx, r12d
    jne .Lprepare_ops
    lea rax, [rip+.Lops]
    mov [rsp], rax
    lea rbx, [rip+.Lobservations]
    mov [rsp+8], rbx
    mov [rsp+16], r12d
    mov dword ptr [rsp+20], 1
    mov rdi, rsp
    call table_dynamic_ops
    cmp eax, r15d
    jne .Lfail
    cmp qword ptr [rbx+16], 0
    jne .Lfail
    xor edx, edx
.Lcheck_ops:
    cmp qword ptr [rbx+16], 0
    jne .Lcheck_untouched
    test edx, edx
    jnz .Lfail
    mov rax, [rbx]
    or rax, [rbx+8]
    jnz .Lfail
    jmp .Lcheck_next
.Lcheck_untouched:
    mov edx, 1
    mov rax, [rbx]
    and rax, [rbx+8]
    and rax, [rbx+16]
    cmp rax, -1
    jne .Lfail
.Lcheck_next:
    add rbx, 24
    cmp rbx, r14
    jne .Lcheck_ops
    xor eax, eax
    test r15d, r15d
    setnz al
    cmp edx, eax
    jne .Lfail
    jmp .Lmeasure_done
.Lmeasure:
    call .Lsample
.Lagain:
    mov rdi, rsp
    lea rsi, [rsp+32]
    mov qword ptr [rsp+32], -1
    mov qword ptr [rsp+40], -1
    mov qword ptr [rsp+48], -1
    call table_lifetime_reclaim
    cmp eax, r15d
    jne .Lfail
    test eax, eax
    jz .Lsample_returned
    mov rax, [rsp+32]
    or rax, [rsp+40]
    or rax, [rsp+48]
    jnz .Lfail
.Lsample_returned:
    call .Lsample
    dec r12d
    jnz .Lagain
.Lmeasure_done:
    # VmHWM is specific to this image, independent of inherited ru_maxrss.
    lea rsi, [rip+.Lstatus]
    call .Lread_proc
    xor edi, edi
    jmp .Lexit
.Lfail:
    mov edi, 1
.Lexit:
    mov eax, 60
    syscall
.Lsample:
    lea rsi, [rip+.Lsmaps]
.Lread_proc:
    mov eax, 257
    mov edi, -100
    xor edx, edx
    syscall
    test rax, rax
    js .Lfail
    mov r13, rax
    xor eax, eax
    mov edi, r13d
    lea rsi, [rsp+264]
    mov edx, 4096
    syscall
    test rax, rax
    jle .Lfail
    mov edx, eax
    call .Lwrite
    mov eax, 3
    mov edi, r13d
    syscall
    ret
.Lwrite:
    mov eax, 1
    mov edi, 1
    syscall
    cmp rax, rdx
    jne .Lfail
    ret
.section .rodata
.Lsmaps: .asciz "/proc/self/smaps_rollup"
.Lstatus: .asciz "/proc/self/status"
.bss
.p2align 5
.Lops: .skip 524288 * 40
.Lobservations: .skip 524288 * 24
.section .note.GNU-stack,"",@progbits
