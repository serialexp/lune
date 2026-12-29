.intel_syntax noprefix

.section .rodata
.balign 16
.Lhalf:
    .quad 0x3fe0000000000000        # 0.5
.Lquarter:
    .quad 0x3fd0000000000000        # 0.25
.Leighth:
    .quad 0x3fc0000000000000        # 0.125
.Lsignbit:
    .quad 0x8000000000000000        # IEEE binary64 sign bit

.text
.balign 64
.globl closure_dispatch
.type closure_dispatch, @function
closure_dispatch:
    # 1. Validation precedence: BAD_ARGS (2) -> OVERFLOW (1) -> CALL_ERR (4) -> OOM (3)
    test rdi, rdi
    jz .Ld_bad_args
    test rsi, rsi
    jz .Ld_bad_args
    mov eax, [rdi+40]               # rounds
    lea ecx, [rax-1]
    cmp ecx, 3
    ja .Ld_bad_args
    test dword ptr [rdi+44], ~3     # flags bits 2..31 must be 0
    jnz .Ld_bad_args

    mov r8, [rdi]                   # steps
    mov r9, [rdi+8]                 # m
    mov rax, 1
    shl rax, 58
    cmp r8, rax
    jae .Ld_overflow
    cmp r9, rax
    jae .Ld_overflow

    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 120                    # rsp = rbp - 160 (16-byte aligned)

    mov [rbp-48], rdi               # in
    mov [rbp-56], rsi               # out
    mov [rbp-64], r8                # steps
    mov [rbp-72], r9                # m

    mov rdx, [rdi+16]               # seed
    mov [rbp-80], rdx
    mov qword ptr [rbp-88], 0       # mmap base (0 = none/stack)

    movsd xmm0, [rdi+24]            # factor
    movapd xmm1, xmm0               # scale0 = factor
    mov rax, [rdi+24]
    btc rax, 63
    movq xmm2, rax                  # scale1 = -factor
    movsd xmm3, xmm0
    mulsd xmm3, [rip+.Lhalf]        # half_f = factor * 0.5
    movsd xmm4, xmm0
    mulsd xmm4, [rip+.Lquarter]     # quarter_f = factor * 0.25

    # Init sibling factories 0 and 1 in registers:
    # F0: acc0=r11, limit0=r12, hits0=r13, scale0=xmm1
    # F1: acc1=r14, limit1=r15, hits1=rbx, scale1=xmm2
    mov rax, 0x5851f42d4c957f2d     # K
    mov r11, rdx                    # acc0 = seed
    mov r14, rdx
    xor r14, rax                    # acc1 = seed ^ K
    imul rax, rdx                   # seed * K
    lea r12, [rax+1]
    and r12d, 4095
    add r12, 256                    # limit0
    lea r15, [rax+2]
    and r15d, 4095
    add r15, 256                    # limit1
    xor r13d, r13d                  # hits0 = 0
    xor ebx, ebx                    # hits1 = 0

    mov rax, rdx                    # last = seed
    test r8, r8
    jz .Ld_phase_a_done

    mov r9, rdx
    shl r9, 1                       # seed << 1
    mov r10d, [rdi+44]              # flags
    mov ecx, 1                      # s = 1

.balign 16
.Ld_loop:
    imul rdx, rax, 131
    add rdx, rcx
    add rdx, r9                     # mix = last * 131 + s + (seed << 1)
    mov rdi, rdx
    shr rdi, 2
    and edi, 255
    sub rdi, 128                    # delta = ((mix >> 2) & 255) - 128
    test r10d, 2
    jnz .Ld_skew
    and edx, 3
    jmp .Ld_tag_ready
.Ld_skew:
    shr rdx, 1
    add rdx, rcx
    and edx, 3
.Ld_tag_ready:
    cmp edx, 1
    jb .Ld_slot0
    je .Ld_slot1
    cmp edx, 2
    je .Ld_slot2

    # Slot 3: f1_adj (or NULL when flags & 1)
    test r10d, 1
    jnz .Ld_call_err
    inc rbx                         # hits1 += 1
    mov rsi, rdi
    and esi, 127
    lea r15, [r15 + rsi - 32]
    cmp r15, 64
    jge .Ld_s3_ok
    and r15d, 63
    add r15, 64
.Ld_s3_ok:
    shl rdi, 3
    add rdi, rbx
    xor r14, rdi                    # acc1 ^= ((delta << 3) + hits1)
    addsd xmm2, xmm4                # scale1 += quarter_f
    lea rax, [r14 + r15]            # last = acc1 + limit1
    inc rcx
    cmp rcx, r8
    jbe .Ld_loop
    jmp .Ld_phase_a_done

.Ld_slot0:
    # Slot 0: f0_step
    inc r13                         # hits0 += 1
    mov rsi, r12
    and esi, 63
    add r11, rdi
    add r11, rsi
    cmp r11, r12
    jle .Ld_s0_le
    sub r11, r12
    addsd xmm1, xmm0                # scale0 += factor
    mov rax, r11
    inc rcx
    cmp rcx, r8
    jbe .Ld_loop
    jmp .Ld_phase_a_done
.Ld_s0_le:
    subsd xmm1, xmm3                # scale0 -= half_f
    mov rax, r11
    inc rcx
    cmp rcx, r8
    jbe .Ld_loop
    jmp .Ld_phase_a_done

.Ld_slot1:
    # Slot 1: f0_adj
    inc r13                         # hits0 += 1
    mov rsi, rdi
    and esi, 127
    lea r12, [r12 + rsi - 32]
    cmp r12, 64
    jge .Ld_s1_ok
    and r12d, 63
    add r12, 64
.Ld_s1_ok:
    shl rdi, 3
    add rdi, r13
    xor r11, rdi                    # acc0 ^= ((delta << 3) + hits0)
    addsd xmm1, xmm4                # scale0 += quarter_f
    lea rax, [r11 + r12]            # last = acc0 + limit0
    inc rcx
    cmp rcx, r8
    jbe .Ld_loop
    jmp .Ld_phase_a_done

.Ld_slot2:
    # Slot 2: f1_step
    inc rbx                         # hits1 += 1
    mov rsi, r15
    and esi, 63
    add r14, rdi
    add r14, rsi
    cmp r14, r15
    jle .Ld_s2_le
    sub r14, r15
    addsd xmm2, xmm0                # scale1 += factor
    mov rax, r14
    inc rcx
    cmp rcx, r8
    jbe .Ld_loop
    jmp .Ld_phase_a_done
.Ld_s2_le:
    subsd xmm2, xmm3                # scale1 -= half_f
    mov rax, r14
    inc rcx
    cmp rcx, r8
    jbe .Ld_loop

.Ld_phase_a_done:
    # Save factory state across Phase B (scale0=xmm1, scale1=xmm2 stay in XMM)
    mov [rbp-104], r11              # acc0
    mov [rbp-112], r12              # limit0
    mov [rbp-120], r13              # hits0
    mov [rbp-128], r14              # acc1
    mov [rbp-136], r15              # limit1
    mov [rbp-144], rbx              # hits1
    mov r14, rax                    # last (preserved across mmap)

    mov rbx, [rbp-72]               # m
    test rbx, rbx
    jz .Ld_phase_c

    # Phase B storage: 32-byte AoS cell {acc@0, scale@8, hits@16, step@24}
    # m <= 512 -> stack fast path (<= 16 KiB, zero syscalls)
    # m > 512  -> single anonymous mmap + munmap
    mov rsi, rbx
    shl rsi, 5                      # bytes = m * 32
    cmp rbx, 512
    ja .Ld_mmap
    sub rsp, rsi                    # 32-byte multiple -> 16-byte aligned
    mov r12, rsp
    jmp .Ld_init_cells

.Ld_mmap:
    add rsi, 4095
    and rsi, -4096                  # page-aligned map_len
    mov [rbp-96], rsi
    xor edi, edi                    # addr = NULL
    mov edx, 3                      # PROT_READ | PROT_WRITE
    mov r10d, 34                    # MAP_PRIVATE | MAP_ANONYMOUS
    mov r8, -1                      # fd = -1
    xor r9d, r9d                    # offset = 0
    mov eax, 9                      # __NR_mmap
    syscall
    cmp rax, -4095
    jae .Ld_oom
    mov [rbp-88], rax
    mov r12, rax

.Ld_init_cells:
    mov r15, [rbp-80]               # seed
    add r15, r14                    # h_acc = seed + last
    mov r9, 0x5851f42d4c957f2d      # K
    mov r10, 0x864b8a7de6d1d609     # exact magic multiplier for u / 61 (shift 69)
    mov r11, 0x7fffffffffffffff     # nonneg mask
    mov rdi, r12                    # cell cursor
    mov ecx, 1                      # i = 1

.balign 16
.Ld_init_loop:
    add r15, r9                     # h = i * K + seed + last
    mov rax, r15
    and eax, 511
    lea rdx, [rcx + rax - 256]
    mov [rdi], rdx                  # cell.acc
    mov rax, r15
    and rax, r11                    # nonneg(h)
    mov rsi, rax
    mul r10                         # rdx = mulhi(nonneg(h), m61)
    shr rdx, 5                      # q = nonneg(h) / 61
    imul rdx, rdx, 61
    sub rsi, rdx                    # nonneg(h) % 61
    add rsi, 3
    mov [rdi+24], rsi               # cell.step
    mov eax, ecx
    and eax, 15
    inc eax
    cvtsi2sd xmm5, eax
    mulsd xmm5, xmm0
    movsd [rdi+8], xmm5             # cell.scale
    mov qword ptr [rdi+16], 0       # cell.hits = 0
    add rdi, 32
    inc rcx
    cmp rcx, rbx
    jbe .Ld_init_loop

    # Phase B rounds: r = 1 .. rounds, i = 1 .. m
    mov rdi, [rbp-48]               # in
    mov r15d, [rdi+40]              # rounds (1..4)
    mov r8, [rbp-80]                # seed
    mov r11, 0x7fffffffffffffff

    # Check if m is power of 2 (includes m == 1)
    lea rax, [rbx-1]
    test rbx, rax
    jnz .Ld_rounds_recip

    # Power-of-2 fast path (mask in r13 = m - 1)
    mov r13, rax
    mov r9d, 1                      # r = 1
.Ld_pow2_round:
    lea r10, [r8 + r9]              # seed + r
    mov ecx, 1                      # i = 1
.balign 16
.Ld_pow2_inner:
    imul rdx, r14, 131
    add rdx, rcx
    add rdx, r10
    and rdx, r13                    # idx0 = nonneg(...) & (m - 1)
    shl rdx, 5
    lea rdi, [r12 + rdx]            # &cell[idx0]

    mov rax, r14
    shr rax, 3
    and eax, 127
    sub rax, 64                     # arg_x

    mov rsi, [rdi+16]
    inc rsi
    mov [rdi+16], rsi               # cell.hits += 1

    mov rdx, [rdi+24]
    imul rdx, r9                    # cell.step * r
    add rax, [rdi]
    add rax, rdx
    mov [rdi], rax                  # cell.acc
    mov r14, rax                    # last = cell.acc

    lea rdx, [rax + rsi]
    movsd xmm5, [rdi+8]
    test dl, 1
    jnz .Ld_pow2_sub
    addsd xmm5, xmm0
    movsd [rdi+8], xmm5
    inc rcx
    cmp rcx, rbx
    jbe .Ld_pow2_inner
    inc r9
    cmp r9, r15
    jbe .Ld_pow2_round
    jmp .Ld_phase_c
.Ld_pow2_sub:
    subsd xmm5, xmm3
    movsd [rdi+8], xmm5
    inc rcx
    cmp rcx, rbx
    jbe .Ld_pow2_inner
    inc r9
    cmp r9, r15
    jbe .Ld_pow2_round
    jmp .Ld_phase_c

.Ld_rounds_recip:
    # Precompute exact reciprocal for non-power-of-2 m >= 3:
    # k = bsr(m), recip = floor(2^(64+k) / m) + 1
    bsr rcx, rbx                    # k in 1..57
    mov [rbp-160], rcx
    xor eax, eax
    mov edx, 1
    shl rdx, cl
    div rbx
    inc rax
    mov r13, rax                    # recip
    mov [rbp-152], rax

    mov r9d, 1                      # r = 1
.Ld_rec_round:
    lea r10, [r8 + r9]              # seed + r
    mov qword ptr [rbp-152], 1      # i = 1 (stored on stack so cl holds shift k!)
    mov rcx, [rbp-160]              # cl = k
.balign 16
.Ld_rec_inner:
    mov rsi, [rbp-152]              # i
    imul rax, r14, 131
    add rax, rsi
    add rax, r10
    and rax, r11                    # u = nonneg(...)
    mov rdi, rax                    # save u
    mul r13                         # rdx = mulhi(u, recip)
    shr rdx, cl                     # q = u / m
    imul rdx, rbx                   # q * m
    sub rdi, rdx                    # idx0 = u % m
    shl rdi, 5
    add rdi, r12                    # &cell[idx0]

    mov rax, r14
    shr rax, 3
    and eax, 127
    sub rax, 64                     # arg_x

    mov rdx, [rdi+16]
    inc rdx
    mov [rdi+16], rdx               # cell.hits += 1

    mov rsi, [rdi+24]
    imul rsi, r9                    # cell.step * r
    add rax, [rdi]
    add rax, rsi
    mov [rdi], rax                  # cell.acc
    mov r14, rax                    # last = cell.acc

    add rdx, rax
    movsd xmm5, [rdi+8]
    test dl, 1
    jnz .Ld_rec_sub
    addsd xmm5, xmm0
    movsd [rdi+8], xmm5
    mov rsi, [rbp-152]
    inc rsi
    mov [rbp-152], rsi
    cmp rsi, rbx
    jbe .Ld_rec_inner
    inc r9
    cmp r9, r15
    jbe .Ld_rec_round
    jmp .Ld_phase_c
.Ld_rec_sub:
    subsd xmm5, xmm3
    movsd [rdi+8], xmm5
    mov rsi, [rbp-152]
    inc rsi
    mov [rbp-152], rsi
    cmp rsi, rbx
    jbe .Ld_rec_inner
    inc r9
    cmp r9, r15
    jbe .Ld_rec_round

.Ld_phase_c:
    # Final aggregates
    mov rax, [rbp-104]              # acc0
    add rax, [rbp-128]              # + acc1
    mov rdx, [rbp-112]              # limit0
    add rdx, [rbp-136]              # + limit1
    add rdx, r14                    # + last
    mov rcx, [rbp-120]              # hits0
    add rcx, [rbp-144]              # + hits1
    xorpd xmm5, xmm5                # +0.0
    addsd xmm5, xmm1                # + scale0
    addsd xmm5, xmm2                # + scale1

    test rbx, rbx
    jz .Ld_store_out

    mov rdi, r12
    mov rsi, rbx
.balign 16
.Ld_sum_loop:
    add rax, [rdi]
    add rcx, [rdi+16]
    addsd xmm5, [rdi+8]
    add rdi, 32
    dec rsi
    jnz .Ld_sum_loop

.Ld_store_out:
    mov rdi, [rbp-56]               # out
    mov [rdi], rax                  # sum_acc
    mov [rdi+8], rdx                # sum_limit
    mov [rdi+16], rcx               # total_hits
    movsd [rdi+24], xmm5            # sum_scale
    mov qword ptr [rdi+56], 0       # fault_step = 0
    mov qword ptr [rdi+64], 0       # probe_present = 0, pad[0..6] = 0

    mov rsi, [rbp-48]               # in
    mov rax, [rsi+32]               # probe
    cmp rax, 1
    jl .Ld_probe_oob
    cmp rax, rbx
    ja .Ld_probe_oob
    dec rax
    shl rax, 5
    lea rsi, [r12 + rax]
    mov rdx, [rsi]
    mov [rdi+32], rdx               # probe_acc
    movsd xmm6, [rsi+8]
    movsd [rdi+40], xmm6            # probe_scale
    mov rdx, [rsi+16]
    mov [rdi+48], rdx               # probe_hits
    mov byte ptr [rdi+64], 1        # probe_present = 1
    jmp .Ld_cleanup

.Ld_probe_oob:
    mov qword ptr [rdi+32], 0
    mov qword ptr [rdi+40], 0       # +0.0
    mov qword ptr [rdi+48], 0

.Ld_cleanup:
    mov rdi, [rbp-88]
    test rdi, rdi
    jz .Ld_ret_ok
    mov rsi, [rbp-96]
    mov eax, 11                     # __NR_munmap
    syscall

.Ld_ret_ok:
    xor eax, eax
.Ld_epilogue:
    lea rsp, [rbp-40]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

.Ld_call_err:
    mov rdi, [rbp-56]               # out
    xor eax, eax
    mov [rdi], rax
    mov [rdi+8], rax
    mov [rdi+16], rax
    mov [rdi+24], rax
    mov [rdi+32], rax
    mov [rdi+40], rax
    mov [rdi+48], rax
    mov [rdi+56], rcx               # fault_step = s (1-based)
    mov [rdi+64], rax               # probe_present = 0, pad = 0
    mov eax, 4                      # CLOSURE_CALL_ERR
    jmp .Ld_epilogue

.Ld_oom:
    mov eax, 3                      # CLOSURE_OOM
    jmp .Ld_epilogue

.Ld_bad_args:
    mov eax, 2                      # CLOSURE_BAD_ARGS
    ret

.Ld_overflow:
    mov eax, 1                      # CLOSURE_OVERFLOW
    ret
.size closure_dispatch, .-closure_dispatch


.balign 64
.globl closure_recurse
.type closure_recurse, @function
closure_recurse:
    # 1. Validation precedence: BAD_ARGS (2) -> OVERFLOW (1)
    test rdi, rdi
    jz .Lr_bad_args
    test rsi, rsi
    jz .Lr_bad_args
    cmp dword ptr [rdi+32], 1       # mode > 1
    ja .Lr_bad_args
    cmp dword ptr [rdi+36], 0       # pad != 0
    jne .Lr_bad_args

    mov rcx, [rdi]                  # tail_steps
    mov r8, [rdi+8]                 # n
    mov rax, 1
    shl rax, 58
    cmp rcx, rax
    jae .Lr_overflow
    mov rax, 1
    shl rax, 28
    cmp r8, rax
    ja .Lr_overflow

    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8                      # 6 pushes + 8 = 56 bytes -> 16-byte aligned

    mov rbx, rsi                    # out
    mov r12, [rdi+16]               # seed
    mov r14d, [rdi+32]              # mode
    movsd xmm4, [rdi+24]            # factor
    movapd xmm3, xmm4               # scale = factor
    movsd xmm1, xmm4
    mulsd xmm1, [rip+.Lhalf]        # half_f
    movsd xmm2, xmm4
    mulsd xmm2, [rip+.Lquarter]     # quarter_f
    movsd xmm5, xmm4
    mulsd xmm5, [rip+.Leighth]      # eighth_f

    # Part 1: 3-state mutual tail-call chain (zero stack growth, pure jmp!)
    mov rax, r12                    # sum = seed
    mov rdx, r12                    # peak = seed
    test rcx, rcx
    jz .Lr_tail_done

.balign 16
.Lr_state_a:
    lea r9, [rax + rax*4]           # sum * 5
    add r9, rcx                     # + rem
    and r9d, 255
    sub r9, 120
    add rax, r9
    cmp rax, rdx
    cmovg rdx, rax
    addsd xmm3, xmm4
    dec rcx
    jz .Lr_tail_done
    test al, 1
    jz .Lr_state_b
    jmp .Lr_state_c

.balign 16
.Lr_state_b:
    lea r9, [rax + rax*2]           # sum * 3
    sub r9, rcx                     # - rem
    and r9d, 127
    sub r9, 60
    sub rax, r9
    cmp rax, rdx
    cmovg rdx, rax
    subsd xmm3, xmm1
    dec rcx
    jz .Lr_tail_done
    test al, 2
    jz .Lr_state_c
    jmp .Lr_state_a

.balign 16
.Lr_state_c:
    mov r9, rax
    xor r9, rcx
    and r9d, 63
    inc r9
    test r14d, r14d
    jnz .Lr_sc_mode1
    add rax, r9
    cmp rax, rdx
    cmovg rdx, rax
    addsd xmm3, xmm2
    dec rcx
    jz .Lr_tail_done
    test al, 4
    jz .Lr_state_a
    jmp .Lr_state_b
.Lr_sc_mode1:
    sub rax, r9
    cmp rax, rdx
    cmovg rdx, rax
    subsd xmm3, xmm2
    dec rcx
    jz .Lr_tail_done
    test al, 4
    jz .Lr_state_a
    jmp .Lr_state_b

.Lr_tail_done:
    mov [rbx], rax                  # out->tail_sum
    mov [rbx+8], rdx                # out->tail_peak
    movsd [rbx+16], xmm3            # out->tail_scale

    # Part 2: Bounded divide-and-conquer 3-value recursion (n)
    test r8, r8
    jz .Lr_tree_zero

    add r12, rax                    # r12 = base + seed (tail_sum + seed)
    mov r13, 0x5851f42d4c957f2d     # K
    movsd xmm6, [rip+.Lsignbit]     # IEEE sign-bit mask
    mov edi, 1                      # lo = 1
    mov rsi, r8                     # hi = n
    call .Lr_reduce                 # returns (rax=sum, rdx=peak, xmm0=scale)

    mov [rbx+24], rax               # out->tree_sum
    mov [rbx+32], rdx               # out->tree_peak
    movsd [rbx+40], xmm0            # out->tree_scale
    jmp .Lr_ret_ok

.Lr_tree_zero:
    xor eax, eax
    mov [rbx+24], rax
    mov [rbx+32], rax
    mov [rbx+40], rax               # +0.0

.Lr_ret_ok:
    xor eax, eax
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

.Lr_bad_args:
    mov eax, 2
    ret

.Lr_overflow:
    mov eax, 1
    ret

# Internal register-packed 3-value return helper:
# In:  rdi = lo, rsi = hi; invariants: r12 = base+seed, r13 = K, r14d = mode,
#      xmm4 = factor, xmm5 = eighth_f, xmm6 = signbit
# Out: rax = sum, rdx = peak, xmm0 = scale
.balign 16
.Lr_reduce:
    cmp rdi, rsi
    je .Lr_leaf

    sub rsp, 40                     # 40 + 8 ret = 48 B/level (depth <= 18 -> <= 864 B)
    mov rax, rsi
    sub rax, rdi
    shr rax, 1
    add rax, rdi                    # mid = lo + ((hi - lo) >> 1)
    mov [rsp], rax                  # save mid
    mov [rsp+8], rsi                # save hi

    mov rsi, rax
    call .Lr_reduce                 # left = reduce(lo, mid)
    mov [rsp+16], rax               # lsum
    mov [rsp+24], rdx               # lpeak
    movsd [rsp+32], xmm0            # lscale

    mov rdi, [rsp]
    inc rdi                         # mid + 1
    mov rsi, [rsp+8]                # hi
    call .Lr_reduce                 # right = reduce(mid + 1, hi)

    mov rcx, [rsp+16]               # lsum
    mov r8, rcx
    xor r8, rax
    and r8d, 31
    sub r8, 16                      # mix = ((lsum ^ rsum) & 31) - 16
    add rax, rcx
    add rax, r8                     # sum = lsum + rsum + mix

    mov r9, [rsp+24]                # lpeak
    cmp r9, rdx
    cmovg rdx, r9                   # cand = max(lpeak, rpeak)
    cmp rax, rdx
    cmovg rdx, rax                  # peak = max(sum, cand)

    movsd xmm1, [rsp+32]            # lscale
    test r14d, r14d
    jnz .Lr_comb_m1
    addsd xmm1, xmm0
    movapd xmm0, xmm1
    add rsp, 40
    ret
.Lr_comb_m1:
    subsd xmm1, xmm0
    addsd xmm1, xmm5                # (lscale - rscale) + eighth_f
    movapd xmm0, xmm1
    add rsp, 40
    ret

.balign 16
.Lr_leaf:
    mov rax, rdi
    imul rax, r13
    add rax, r12                    # h = lo * K + base + seed
    and eax, 511
    sub rax, 256                    # w = (nonneg(h) & 511) - 256
    mov rdx, rax                    # peak = w
    mov ecx, edi
    and ecx, 15
    inc ecx
    cvtsi2sd xmm0, ecx
    mulsd xmm0, xmm4                # s = ((lo & 15) + 1) * factor
    test r14d, r14d
    jz .Lr_leaf_ret
    test dil, 1
    jnz .Lr_leaf_ret
    xorpd xmm0, xmm6                # if mode == 1 && (lo & 1) == 0: s = -s
.Lr_leaf_ret:
    ret
.size closure_recurse, .-closure_recurse

.section .note.GNU-stack,"",@progbits
