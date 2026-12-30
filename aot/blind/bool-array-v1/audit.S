# Same-process memory/RSS/ENOMEM/zero-syscall audit for bool-array-v1.
# Modes:
#   a: Seam A stack n=256 (0 syscalls)
#   b: Seam A stack n=4096 (0 syscalls)
#   c: Seam A large n=131072 (mmap + clean munmap)
#   d: Seam B stack n=4096 (0 syscalls)
#   e: Seam C stack seqs=2, n=1024 (0 syscalls)
#   f: Seam C ENOMEM injection (when=2 -> mmap #1 released, BA_OOM, prefix preserved, tail untouched)
#   g: Seam C mid-stream BA_BAD_ARGS cleanup (16x calls, constant anonymous RSS)
#   h: Seam D stack rounds=64, max_n=4096 (0 syscalls)
#   i: Seam D churn lo rounds=1, max_n=65536
#   j: Seam D churn hi rounds=64, max_n=65536 (same maps & flat RSS as i)
#   k: Seam D ENOMEM injection (when=2 with OOM_PROBE -> mmap #1 released, *out zeroed, BA_OOM)
.intel_syntax noprefix
.text
.globl _start, cli_start
_start:
cli_start:
    cmp qword ptr [rsp], 2
    jne .Lfail
    mov rbx, [rsp+16]
    movzx r12d, byte ptr [rbx]
    cmp byte ptr [rbx+1], 0
    jne .Lfail
    sub rsp, 4608
    and rsp, -16
    # Pre-touch stack buffer [rsp+4096] down through 36 KiB below rsp before sample 1
    lea rax, [rsp+4096]
    mov ecx, 11
.Lwarm:
    mov byte ptr [rax], 0
    sub rax, 4096
    loop .Lwarm

    cmp r12d, 'a'
    je .Lm_a
    cmp r12d, 'b'
    je .Lm_b
    cmp r12d, 'c'
    je .Lm_c
    cmp r12d, 'd'
    je .Lm_d
    cmp r12d, 'e'
    je .Lm_e
    cmp r12d, 'f'
    je .Lm_f
    cmp r12d, 'g'
    je .Lm_g
    cmp r12d, 'h'
    je .Lm_h
    cmp r12d, 'i'
    je .Lm_i
    cmp r12d, 'j'
    je .Lm_j
    cmp r12d, 'k'
    je .Lm_k
    jmp .Lfail

.Lm_a:
    mov r14d, 256
    jmp .Lm_bulk_run
.Lm_b:
    mov r14d, 4096
    jmp .Lm_bulk_run
.Lm_c:
    mov r14d, 131072
.Lm_bulk_run:
    lea rbx, [rip+.Lfills]
    mov dword ptr [rbx+0], 1
    mov dword ptr [rbx+4], r14d
    mov dword ptr [rbx+8], 2
    mov dword ptr [rbx+12], 0
    mov dword ptr [rbx+16], 1
    mov eax, r14d
    shr eax, 1
    mov dword ptr [rbx+20], eax
    mov dword ptr [rbx+24], 1
    mov dword ptr [rbx+28], 0
    call .Lsample
    lea rax, [rip+.Lfills]
    mov [rsp+0], rax
    mov qword ptr [rsp+8], 0
    mov qword ptr [rsp+16], 0
    mov [rsp+24], r14d
    mov dword ptr [rsp+28], 2
    mov dword ptr [rsp+32], 0
    mov dword ptr [rsp+36], 0
    mov rdi, rsp
    lea rsi, [rsp+64]
    call ba_bulk_fill
    test eax, eax
    jnz .Lfail
    cmp [rsp+64], r14
    jne .Lfail
    call .Lsample
    jmp .Ldone

.Lm_d:
    lea rbx, [rip+.Lsweeps]
    mov dword ptr [rbx+0], 2
    mov dword ptr [rbx+4], 4096
    mov dword ptr [rbx+8], 2
    mov dword ptr [rbx+12], 1
    mov dword ptr [rbx+16], 2
    mov dword ptr [rbx+20], 0
    mov dword ptr [rbx+24], 3
    mov dword ptr [rbx+28], 4096
    mov dword ptr [rbx+32], 3
    mov dword ptr [rbx+36], 1
    mov dword ptr [rbx+40], 3
    mov dword ptr [rbx+44], 0
    call .Lsample
    lea rax, [rip+.Lsweeps]
    mov [rsp+0], rax
    mov qword ptr [rsp+8], 0
    mov dword ptr [rsp+16], 4096
    mov dword ptr [rsp+20], 2
    mov dword ptr [rsp+24], 0
    mov dword ptr [rsp+28], 2
    mov rdi, rsp
    lea rsi, [rsp+64]
    call ba_strided_sweep
    test eax, eax
    jnz .Lfail
    cmp qword ptr [rsp+64], 4096
    jne .Lfail
    call .Lsample
    jmp .Ldone

.Lm_e:
    # Seam C stack-only: 2 seqs, 2048 ops up to index 1024 each
    lea rbx, [rip+.Ldyn_ops]
    lea r14, [rip+.Ldyn_obs]
    xor ecx, ecx
.Lm_e_fill:
    mov eax, ecx
    shr eax, 1
    inc eax                        # idx = 1..1024
    mov [rbx+0], rax
    mov edx, ecx
    and edx, 1                     # target = 0 or 1
    mov [rbx+8], edx
    mov dword ptr [rbx+12], 1      # BA_OP_WRITE
    mov dword ptr [rbx+16], 2      # BA_TRUE
    mov dword ptr [rbx+20], 0
    mov qword ptr [r14+0], 0
    mov qword ptr [r14+8], 0
    add rbx, 24
    add r14, 16
    inc ecx
    cmp ecx, 2048
    jb .Lm_e_fill
    call .Lsample
    lea rax, [rip+.Ldyn_ops]
    mov [rsp+0], rax
    lea rax, [rip+.Ldyn_obs]
    mov [rsp+8], rax
    mov dword ptr [rsp+16], 2
    mov dword ptr [rsp+20], 2048
    mov rdi, rsp
    call ba_dynamic_ops
    test eax, eax
    jnz .Lfail
    call .Lsample
    jmp .Ldone

.Lm_f:
    # Seam C ENOMEM injection: op 0 maps seq 0 (idx=20000 -> mmap #1),
    # op 1 tries to map seq 1 (idx=20000 -> mmap #2 fails ENOMEM!).
    lea rbx, [rip+.Ldyn_ops]
    lea r14, [rip+.Ldyn_obs]
    mov qword ptr [rbx+0], 20000
    mov dword ptr [rbx+8], 0
    mov dword ptr [rbx+12], 1      # WRITE
    mov dword ptr [rbx+16], 2      # TRUE
    mov dword ptr [rbx+20], 0
    mov qword ptr [rbx+24], 20000
    mov dword ptr [rbx+32], 1
    mov dword ptr [rbx+36], 1      # WRITE
    mov dword ptr [rbx+40], 2      # TRUE
    mov dword ptr [rbx+44], 0
    # Sentinel obs
    mov qword ptr [r14+0], -1
    mov qword ptr [r14+8], -1
    mov qword ptr [r14+16], -1
    mov qword ptr [r14+24], -1
    call .Lsample
    lea rax, [rip+.Ldyn_ops]
    mov [rsp+0], rax
    mov [rsp+8], r14
    mov dword ptr [rsp+16], 2
    mov dword ptr [rsp+20], 2
    mov rdi, rsp
    call ba_dynamic_ops
    cmp eax, 2                     # BA_OOM
    jne .Lfail
    # obs[0] must be completed (status==0), obs[1] untouched (-1)
    cmp dword ptr [r14+8], 0
    jne .Lfail
    cmp dword ptr [r14+24], -1
    jne .Lfail
    call .Lsample
    jmp .Ldone

.Lm_g:
    # Seam C mid-stream BA_BAD_ARGS cleanup x16
    lea rbx, [rip+.Ldyn_ops]
    lea r14, [rip+.Ldyn_obs]
    mov qword ptr [rbx+0], 20000
    mov dword ptr [rbx+8], 0
    mov dword ptr [rbx+12], 1
    mov dword ptr [rbx+16], 2
    mov dword ptr [rbx+20], 0
    mov qword ptr [rbx+24], 1
    mov dword ptr [rbx+32], 0
    mov dword ptr [rbx+36], 99     # invalid action -> BA_BAD_ARGS
    mov dword ptr [rbx+40], 0
    mov dword ptr [rbx+44], 0
    mov qword ptr [r14+0], -1
    mov qword ptr [r14+8], -1
    mov qword ptr [r14+16], -1
    mov qword ptr [r14+24], -1
    call .Lsample
    mov r12d, 16
.Lm_g_loop:
    lea rax, [rip+.Ldyn_ops]
    mov [rsp+0], rax
    mov [rsp+8], r14
    mov dword ptr [rsp+16], 1
    mov dword ptr [rsp+20], 2
    mov rdi, rsp
    call ba_dynamic_ops
    cmp eax, 1                     # BA_BAD_ARGS
    jne .Lfail
    call .Lsample
    dec r12d
    jnz .Lm_g_loop
    jmp .Ldone

.Lm_h:
    mov dword ptr [rsp+0], 64      # rounds
    mov dword ptr [rsp+4], 4096    # max_n (stack-only)
    mov dword ptr [rsp+8], 6       # strides
    mov dword ptr [rsp+12], 12345  # seed
    mov dword ptr [rsp+16], 1      # VARY_SIZE
    mov dword ptr [rsp+20], 0
    mov r15d, 0
    jmp .Lm_churn_exec

.Lm_i:
    mov dword ptr [rsp+0], 1       # rounds=1
    mov dword ptr [rsp+4], 65536   # max_n (mmap)
    mov dword ptr [rsp+8], 8
    mov dword ptr [rsp+12], 12345
    mov dword ptr [rsp+16], 1
    mov dword ptr [rsp+20], 0
    mov r15d, 0
    jmp .Lm_churn_exec

.Lm_j:
    mov dword ptr [rsp+0], 64      # rounds=64
    mov dword ptr [rsp+4], 65536   # max_n (reused mmap)
    mov dword ptr [rsp+8], 8
    mov dword ptr [rsp+12], 12345
    mov dword ptr [rsp+16], 1
    mov dword ptr [rsp+20], 0
    mov r15d, 0
    jmp .Lm_churn_exec

.Lm_k:
    mov dword ptr [rsp+0], 4       # rounds
    mov dword ptr [rsp+4], 65536   # max_n -> mmap #1
    mov dword ptr [rsp+8], 4
    mov dword ptr [rsp+12], 12345
    mov dword ptr [rsp+16], 5      # VARY_SIZE | OOM_PROBE -> mmap #2 fails ENOMEM!
    mov dword ptr [rsp+20], 0
    mov r15d, 2                    # expect BA_OOM

.Lm_churn_exec:
    call .Lsample
    mov rdi, rsp
    lea rsi, [rsp+64]
    mov qword ptr [rsp+64], -1
    mov qword ptr [rsp+72], -1
    mov qword ptr [rsp+80], -1
    mov qword ptr [rsp+88], -1
    mov qword ptr [rsp+96], -1
    call ba_round_churn
    cmp eax, r15d
    jne .Lfail
    test eax, eax
    jz .Lm_churn_samp
    # On BA_OOM, *out must be completely zeroed!
    mov rax, [rsp+64]
    or rax, [rsp+72]
    or rax, [rsp+80]
    or rax, [rsp+88]
    or rax, [rsp+96]
    jnz .Lfail
.Lm_churn_samp:
    call .Lsample

.Ldone:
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
    lea rsi, [rsp+256]
    mov edx, 4096
    syscall
    test rax, rax
    jle .Lfail
    mov edx, eax
    mov eax, 1
    mov edi, 1
    syscall
    cmp rax, rdx
    jne .Lfail
    mov eax, 3
    mov edi, r13d
    syscall
    ret

.section .rodata
.Lsmaps:  .asciz "/proc/self/smaps_rollup"
.Lstatus: .asciz "/proc/self/status"
.bss
.p2align 12
.Lfills:   .skip 32 * 16
.Lsweeps:  .skip 32 * 24
.Ldyn_ops: .skip 2048 * 24
.Ldyn_obs: .skip 2048 * 16
.section .note.GNU-stack,"",@progbits
