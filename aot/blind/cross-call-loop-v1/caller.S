# Trusted freestanding whole-process adapter for cross-call-loop-v1.
# Reads 96-byte WireHeader + payload from stdin; writes 40-byte summary (+ optional full dump).
.intel_syntax noprefix
.text
.globl _start, cli_start
_start:
cli_start:
    mov rbx, rsp
    sub rsp, 4608
    and rsp, -16
    xor r14d, r14d                  # optional mmap base
    xor r15d, r15d                  # optional mmap size
    mov dword ptr [rsp + 288], 1    # out_fd = stdout
    cmp qword ptr [rbx], 1
    je .Lread_hdr
    cmp qword ptr [rbx], 2
    jne .Lbad
    mov rsi, [rbx + 16]             # output file path for full-transcript parity
    mov edi, -100                   # AT_FDCWD
    mov edx, 193                    # O_WRONLY | O_CREAT | O_EXCL
    mov r10d, 384                   # 0600
    mov eax, 257                    # openat
    syscall
    test rax, rax
    js .Lbad
    mov [rsp + 288], eax
.Lread_hdr:
    # [rsp + 0 .. 95]: WireHeader (96 B)
    # [rsp + 96 .. 191]: LoopIntIn / LoopFpIn / LoopCallIn (up to 96 B)
    # [rsp + 192 .. 239]: Output summary (40 B) + padding
    # [rsp + 240 .. 287]: LoopParams (48 B)
    # [rsp + 288]: out_fd (u32), [rsp + 296]: dst_ptr, [rsp + 304]: dst_bytes
    # [rsp + 320 .. 351]: LoopState (32 B)
    # [rsp + 384 .. 4479]: small stack scratch (4096 B)
    mov rsi, rsp
    mov edx, 96
    call .Lread_all

    mov eax, [rsp]                  # kind
    mov ebp, [rsp + 4]              # n (zero-extended in rbp)
    cmp eax, 0
    je .Lkind_int
    cmp eax, 1
    je .Lkind_fp
    cmp eax, 2
    je .Lkind_call
    jmp .Lbad

# Helper: compute alias_extra in eax from alias_kind in ecx
.Lalias_extra:
    xor eax, eax
    cmp ecx, 2
    je 1f
    cmp ecx, 4
    je 1f
    cmp ecx, 3
    je 2f
    ret
1:  mov eax, 1
    ret
2:  mov eax, 3
    ret

# Helper: allocate rdi bytes (stack if <= 4096, else mmap); returns base in rax
.Lalloc_work:
    cmp rdi, 4096
    ja .Law_mmap
    lea rax, [rsp + 384]
    ret
.Law_mmap:
    add rdi, 4095
    and rdi, -4096
    mov r15, rdi
    mov rsi, rdi
    xor edi, edi
    mov edx, 3                      # PROT_READ | PROT_WRITE
    mov r10d, 0x22                  # MAP_PRIVATE | MAP_ANONYMOUS
    mov r8, -1
    xor r9d, r9d
    mov eax, 9                      # mmap
    syscall
    cmp rax, -4095
    jae .Lbad
    mov r14, rax
    ret

# ---------------- KIND 0: loop_int_pipeline ----------------
.Lkind_int:
    cmp ebp, 262144
    ja .Lbad
    mov ecx, [rsp + 20]             # alias_kind
    call .Lalias_extra              # eax = extra
    mov r12d, ebp
    add r12, rax                    # r12 = total = n + extra
    # Allocate (total + 2*n) * 8 bytes
    lea rdi, [r12 + rbp * 2]
    shl rdi, 3
    call .Lalloc_work
    mov r13, rax                    # base

    # Read src[total]
    mov rdx, r12
    shl rdx, 3
    test rdx, rdx
    jz .Lki_no_src
    mov rsi, r13
    call .Lread_all
.Lki_no_src:
    # Determine src_ptr (rax), dst_ptr (rbx), aux_ptr (r8)
    lea r8, [r13 + r12 * 8]         # default after src[total]
    mov ecx, [rsp + 20]             # alias_kind
    test ecx, ecx
    jz .Lki_disjoint
    cmp ecx, 1
    je .Lki_inplace
    cmp ecx, 2
    je .Lki_fwd1
    cmp ecx, 3
    je .Lki_fwd3
    cmp ecx, 4
    je .Lki_bwd1
    jmp .Lbad
.Lki_disjoint:
    mov rax, r13                    # src
    mov rbx, r8                     # dst = base + total*8
    lea r8, [rbx + rbp * 8]         # aux = dst + n*8
    # Pre-fill dst with sentinel 0x55aa55aa13572468 for exact fault-suffix parity
    mov rcx, rbp
    test rcx, rcx
    jz .Lki_read_aux
    movabs rdx, 0x55aa55aa13572468
    mov rdi, rbx
1:  mov [rdi], rdx
    add rdi, 8
    dec rcx
    jnz 1b
    jmp .Lki_read_aux
.Lki_inplace:
    mov rax, r13
    mov rbx, r13
    jmp .Lki_read_aux
.Lki_fwd1:
    mov rax, r13
    lea rbx, [r13 + 8]
    jmp .Lki_read_aux
.Lki_fwd3:
    mov rax, r13
    lea rbx, [r13 + 24]
    jmp .Lki_read_aux
.Lki_bwd1:
    lea rax, [r13 + 8]
    mov rbx, r13
.Lki_read_aux:
    mov [rsp + 296], rbx            # save dst_ptr
    cmp dword ptr [rsp + 12], 2     # mode == floordiv?
    jne .Lki_call
    cmp dword ptr [rsp + 16], 2     # div_kind == array?
    jne .Lki_call
    mov rdx, rbp
    shl rdx, 3
    test rdx, rdx
    jz .Lki_call
    push rax
    push r8
    mov rsi, r8
    call .Lread_all
    pop r8
    pop rax
.Lki_call:
    # Populate LoopIntIn at [rsp + 96]
    test ebp, ebp
    jnz 1f
    xor eax, eax
    xor ebx, ebx
    xor r8d, r8d
1:  mov [rsp + 96], rax             # src
    mov [rsp + 104], r8             # aux
    mov [rsp + 112], rbx            # dst
    mov rax, [rsp + 32]             # mul
    mov [rsp + 120], rax
    mov rax, [rsp + 40]             # add
    mov [rsp + 128], rax
    mov rax, [rsp + 48]             # divisor
    mov [rsp + 136], rax
    mov rax, [rsp + 56]             # clamp_lo
    mov [rsp + 144], rax
    mov rax, [rsp + 64]             # clamp_hi
    mov [rsp + 152], rax
    mov rax, [rsp + 72]             # init_acc
    mov [rsp + 160], rax
    mov [rsp + 168], ebp            # n
    mov eax, [rsp + 8]              # passes
    mov [rsp + 172], eax
    mov eax, [rsp + 12]             # mode
    mov [rsp + 176], eax
    mov eax, [rsp + 16]             # div_kind
    mov [rsp + 180], eax

    lea rdi, [rsp + 96]
    lea rsi, [rsp + 192]
    call loop_int_pipeline
    mov eax, eax
    mov [rsp + 224], rax            # status (u64)
    # Write 40-byte summary
    lea rsi, [rsp + 192]
    mov edx, 40
    call .Lwrite_all
    cmp dword ptr [rsp + 24], 1     # full?
    jne .Lok
    mov rdx, rbp
    shl rdx, 3
    test rdx, rdx
    jz .Lok
    mov rsi, [rsp + 296]            # dst_ptr
    call .Lwrite_all
    jmp .Lok

# ---------------- KIND 1: loop_fp_blend ----------------
.Lkind_fp:
    cmp ebp, 262144
    ja .Lbad
    mov ecx, [rsp + 20]
    call .Lalias_extra
    mov r12d, ebp
    add r12, rax                    # total
    # Allocate (total + 3*n) * 8 bytes
    lea rdi, [r12 + rbp * 2]
    add rdi, rbp
    shl rdi, 3
    call .Lalloc_work
    mov r13, rax                    # a_base
    # Read a[total], b[n], c[n]
    mov rdx, r12
    add rdx, rbp
    add rdx, rbp
    shl rdx, 3
    test rdx, rdx
    jz .Lkf_ptrs
    mov rsi, r13
    call .Lread_all
.Lkf_ptrs:
    lea r8, [r13 + r12 * 8]         # b
    lea r9, [r8 + rbp * 8]          # c
    lea r10, [r9 + rbp * 8]         # dst_sep
    mov ecx, [rsp + 20]
    test ecx, ecx
    jz .Lkf_disjoint
    cmp ecx, 1
    je .Lkf_inplace
    cmp ecx, 2
    je .Lkf_fwd1
    cmp ecx, 3
    je .Lkf_fwd3
    cmp ecx, 4
    je .Lkf_bwd1
    jmp .Lbad
.Lkf_disjoint:
    mov rax, r13
    mov rbx, r10
    jmp .Lkf_call
.Lkf_inplace:
    mov rax, r13
    mov rbx, r13
    jmp .Lkf_call
.Lkf_fwd1:
    mov rax, r13
    lea rbx, [r13 + 8]
    jmp .Lkf_call
.Lkf_fwd3:
    mov rax, r13
    lea rbx, [r13 + 24]
    jmp .Lkf_call
.Lkf_bwd1:
    lea rax, [r13 + 8]
    mov rbx, r13
.Lkf_call:
    mov [rsp + 296], rbx            # dst_ptr
    test ebp, ebp
    jnz 1f
    xor eax, eax
    xor ebx, ebx
    xor r8d, r8d
    xor r9d, r9d
1:  mov [rsp + 96], rax             # a
    mov [rsp + 104], r8             # b
    mov [rsp + 112], r9             # c
    mov [rsp + 120], rbx            # dst
    mov rax, [rsp + 32]             # alpha
    mov [rsp + 128], rax
    mov rax, [rsp + 40]             # beta
    mov [rsp + 136], rax
    mov rax, [rsp + 48]             # lo
    mov [rsp + 144], rax
    mov rax, [rsp + 56]             # hi
    mov [rsp + 152], rax
    mov rax, [rsp + 64]             # init_sum
    mov [rsp + 160], rax
    mov [rsp + 168], ebp            # n
    mov eax, [rsp + 8]              # passes
    mov [rsp + 172], eax
    mov eax, [rsp + 12]             # mode
    mov [rsp + 176], eax
    mov dword ptr [rsp + 180], 0    # pad

    lea rdi, [rsp + 96]
    lea rsi, [rsp + 192]
    call loop_fp_blend
    mov eax, eax
    mov [rsp + 224], rax
    lea rsi, [rsp + 192]
    mov edx, 40
    call .Lwrite_all
    cmp dword ptr [rsp + 24], 1
    jne .Lok
    mov rdx, rbp
    shl rdx, 3
    test rdx, rdx
    jz .Lok
    mov rsi, [rsp + 296]
    call .Lwrite_all
    jmp .Lok

# ---------------- KIND 2: loop_cross_call ----------------
.Lkind_call:
    cmp ebp, 131072
    ja .Lbad
    # Copy LoopParams (48 B) from hdr.words[0..5] to [rsp + 240]
    mov rax, [rsp + 32]
    mov [rsp + 240], rax
    mov rax, [rsp + 40]
    mov [rsp + 248], rax
    mov rax, [rsp + 48]
    mov [rsp + 256], rax
    mov rax, [rsp + 56]
    mov [rsp + 264], rax
    mov rax, [rsp + 64]
    mov [rsp + 272], rax
    mov rax, [rsp + 72]
    mov [rsp + 280], rax
    # Read initial LoopState (32 B) into [rsp + 320]
    lea rsi, [rsp + 320]
    mov edx, 32
    call .Lread_all
    # Allocate recs[n] (32 * n bytes)
    mov rdi, rbp
    shl rdi, 5
    call .Lalloc_work
    mov r13, rax                    # recs
    mov rdx, rbp
    shl rdx, 5
    test rdx, rdx
    jz .Lkc_call
    mov rsi, r13
    call .Lread_all
.Lkc_call:
    mov rax, r13
    test ebp, ebp
    jnz 1f
    xor eax, eax
1:  mov [rsp + 96], rax             # recs
    lea rax, [rsp + 240]
    mov [rsp + 104], rax            # params
    lea rax, [rsp + 320]
    mov [rsp + 112], rax            # state
    xor eax, eax
    cmp dword ptr [rsp + 12], 2     # mode == callback?
    jne 2f
    lea rax, [rip + .Ldefault_cb]
2:  mov [rsp + 120], rax            # callback
    mov [rsp + 128], ebp            # n
    mov eax, [rsp + 8]              # passes
    mov [rsp + 132], eax
    mov eax, [rsp + 12]             # mode
    mov [rsp + 136], eax
    mov dword ptr [rsp + 140], 0    # pad

    lea rdi, [rsp + 96]
    lea rsi, [rsp + 192]            # LoopCallOut (16 B: digest, completed, fault_pass)
    call loop_cross_call
    mov eax, eax
    # Pack 40-byte summary at [rsp + 192]:
    # 0: digest (already at [rsp+192]), 8: state.acc, 16: state.wsum,
    # 24: completed|fault_pass (move from [rsp+200]!), 32: status
    mov rdx, [rsp + 200]            # completed | (fault_pass << 32)
    mov [rsp + 216], rdx
    mov rdx, [rsp + 320]            # state.acc
    mov [rsp + 200], rdx
    mov rdx, [rsp + 336]            # state.wsum
    mov [rsp + 208], rdx
    mov [rsp + 224], rax            # status
    lea rsi, [rsp + 192]
    mov edx, 40
    call .Lwrite_all
    cmp dword ptr [rsp + 24], 1
    jne .Lok
    lea rsi, [rsp + 240]            # params (48 B)
    mov edx, 48
    call .Lwrite_all
    lea rsi, [rsp + 320]            # state (32 B)
    mov edx, 32
    call .Lwrite_all
    mov rdx, rbp
    shl rdx, 5
    test rdx, rdx
    jz .Lok
    mov rsi, r13                    # recs[n]
    call .Lwrite_all

.Lok:
    xor ebx, ebx
    jmp .Lexit
.Lbad:
    mov ebx, 2
.Lexit:
    test r14, r14
    jz .Lno_unmap
    mov rdi, r14
    mov rsi, r15
    mov eax, 11                     # munmap
    syscall
.Lno_unmap:
    mov edi, ebx
    mov eax, 231                    # exit_group
    syscall

# Built-in default callback matching judge.zig::defaultCallback & scripts.mah
# rdi = rec, rsi = params, rdx = state
.p2align 4
.Ldefault_cb:
    mov rax, [rdi + 8]              # rec->val
    imul rax, [rsi]                 # * params->scale
    add rax, [rsi + 8]              # + params->bias
    mov rcx, [rsi + 24]             # clamp_lo
    cmp rax, rcx
    cmovl rax, rcx
    mov rcx, [rsi + 32]             # clamp_hi
    cmp rax, rcx
    cmovg rax, rcx
    mov [rdi + 8], rax
    add [rdx], rax                  # state->acc += v
    inc qword ptr [rdx + 24]        # state->events += 1
    test byte ptr [rdi + 28], 1     # rec->flags & 1
    jz 1f
    mov rcx, [rdi]                  # rec->key
    and rcx, 15
    sub rcx, 7
    add [rsi + 8], rcx              # params->bias += (key & 15) - 7
    xor qword ptr [rsi], 1          # params->scale ^= 1
1:  xor eax, eax
    ret

# Read exact rdx bytes from fd 0 into rsi
.Lread_all:
    test rdx, rdx
    jz .Lio_done
.Lra_loop:
    xor edi, edi
    xor eax, eax                    # read
    syscall
    test rax, rax
    jle .Lbad
    add rsi, rax
    sub rdx, rax
    jnz .Lra_loop
.Lio_done:
    ret

# Write exact rdx bytes from rsi to out_fd ([rsp+288] -> note caller rsp shifted by 8 for ret!)
.Lwrite_all:
    test rdx, rdx
    jz .Lio_done
.Lwa_loop:
    mov edi, [rsp + 296]            # out_fd (288 + 8 return addr!)
    mov eax, 1                      # write
    syscall
    test rax, rax
    jle .Lbad
    add rsi, rax
    sub rdx, rax
    jnz .Lwa_loop
    ret

.section .note.GNU-stack,"",@progbits
