# Closed-shape keyed records v1 — handwritten x86-64-v3 reference.
# Retained layout (33 B/record): single allocation holding
#   ctrl[n]   : 1 B/row (bit 0 = active, bit 1 = bonus_present), L2-resident
#   scale[n]  : 8 B/row (IEEE binary64), contiguous for B1/C
#   core[n]   : 24 B/row ({i64 id, i64 weight, i64 bonus}), cache-line packed for B2 gathers
# Stack fast path (<=17 KiB) for 1 <= n <= 512 (zero syscalls); single anonymous
# mmap + munmap for n > 512. Runtime exact multiply-high reciprocals eliminate
# divisions in all hot loops. record_churn is 100% register-resident, zero syscalls.
.intel_syntax noprefix
.text
.p2align 6
.globl record_retained, record_churn

record_retained:
    # Validate before any allocation or syscall; preserve *out on failure.
    mov eax, [rdi+32]               # passes
    dec eax
    cmp eax, 3
    ja .Lr_bad_args
    test dword ptr [rdi+36], -2     # flags & ~1
    jnz .Lr_bad_args
    mov rax, [rdi]                  # n
    mov rdx, rax
    shr rdx, 58
    jnz .Lr_overflow
    test rax, rax
    jz .Lr_zero

    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 216                    # [rbp-48..-128] locals + [rbp-256..-129] 16-entry scale table (16B aligned)

    mov [rbp-48], rdi               # in
    mov [rbp-56], rsi               # out
    mov r12, rax                    # r12 = n
    mov eax, [rdi+32]
    mov [rbp-112], rax              # passes
    mov eax, [rdi+36]
    mov [rbp-120], rax              # flags

    # Compute ctrl_bytes = (n + 63) & ~63, total_bytes = ctrl_bytes + 32 * n.
    lea rcx, [r12+63]
    and rcx, -64                    # rcx = ctrl_bytes
    mov rbx, r12
    shl rbx, 5                      # 32 * n
    lea r14, [rcx+rbx]              # r14 = total_bytes

    cmp r12, 512
    ja .Lr_mmap
    # Stack fast path for 1 <= n <= 512 (<= 16,896 B, zero syscalls).
    sub rsp, r14
    and rsp, -64
    mov r13, rsp                    # r13 = ctrl_ptr
    mov qword ptr [rbp-64], 0       # base = 0 (stack)
    mov qword ptr [rbp-72], 0       # map_len = 0
    jmp .Lr_ptrs

.Lr_mmap:
    mov rsi, r14                    # length
    mov rbx, rcx                    # preserve ctrl_bytes across syscall
    xor edi, edi
    mov edx, 3                      # PROT_READ | PROT_WRITE
    mov r10d, 34                    # MAP_PRIVATE | MAP_ANONYMOUS
    mov r8, -1
    xor r9d, r9d
    mov eax, 9                      # __NR_mmap
    syscall
    cmp rax, -4095
    jae .Lr_oom
    mov r13, rax                    # r13 = ctrl_ptr
    mov [rbp-64], rax               # base
    mov [rbp-72], r14               # map_len
    mov rcx, rbx                    # restore ctrl_bytes

.Lr_ptrs:
    lea r14, [r13+rcx]              # r14 = scale_ptr
    lea r15, [r14+r12*8]            # r15 = core_ptr
    mov [rbp-80], r14
    mov [rbp-88], r15

    # Precompute 16 exact IEEE binary64 values: tbl[k] = f64(k + 1) * factor (k = 0..15).
    mov rdi, [rbp-48]
    movsd xmm1, [rdi+16]            # factor
    xor eax, eax
.Lr_tbl:
    lea edx, [rax+1]
    cvtsi2sd xmm0, edx
    mulsd xmm0, xmm1
    movsd [rbp-256+rax*8], xmm0
    inc eax
    cmp eax, 16
    jb .Lr_tbl

    # Phase A: populate i = 1..n (idx = 0..n-1).
    mov rbx, [rdi+8]                # seed
    movabs r8, 0x5851f42d4c957f2d   # K
    movabs r9, 0xa8e83f5717c0a8e9   # M97 = ceil(2^70 / 97)
    lea rsi, [rbx+r8]               # h = 1*K + seed
    mov r10, rbx
    and r10d, 255
    inc r10                         # id = 1 + (seed & 255)
    xor ecx, ecx                    # idx = 0
    mov r11, r15                    # core cursor
.p2align 4
.Lr_phaseA:
    mov [r11], r10                  # core[idx].id
    mov rax, rsi
    btr rax, 63                     # nonneg(h)
    mov rdi, rax
    mul r9
    shr rdx, 6
    imul rdx, rdx, 97
    sub rdi, rdx
    inc rdi                         # weight = (nonneg(h) % 97) + 1
    mov [r11+8], rdi

    lea eax, [rcx+1]
    and eax, 15
    movsd xmm0, [rbp-256+rax*8]
    movsd [r14+rcx*8], xmm0         # scale[idx]

    mov rdx, rsi
    shr rdx, 8
    xor eax, eax
    test dl, 3
    sete al                         # active
    test dl, 12
    sete dl                         # bonus_present
    movzx edx, dl
    lea edx, [rax+rdx*2]
    mov [r13+rcx], dl               # ctrl[idx]

    lea rax, [rdi+rdi*2]            # weight * 3
    lea edx, [rcx+1]
    and edx, 31
    add rax, rdx
    mov [r11+16], rax               # core[idx].bonus

    add rsi, r8                     # h += K
    inc r10                         # id += 1
    add r11, 24
    inc rcx
    cmp rcx, r12
    jb .Lr_phaseA

    # Precompute exact runtime reciprocal for nonneg(mix) % n.
    lea rax, [r12-1]
    test r12, rax
    jz .Lr_pow2
    bsr rcx, r12                    # k = bsr(n), 2^k < n < 2^(k+1)
    mov edx, 1
    shl rdx, cl                     # rdx = 1 << k
    xor eax, eax
    div r12                         # rax = 2^(64+k) / n
    inc rax                         # M = floor(2^(64+k) / n) + 1
    mov [rbp-96], rax               # rec_M
    mov [rbp-104], rcx              # rec_shift
    jmp .Lr_passes
.Lr_pow2:
    mov qword ptr [rbp-96], 0
    mov [rbp-104], rax              # mask = n - 1

.Lr_passes:
    mov qword ptr [rbp-128], 1      # pass = 1
.Lr_pass_loop:
    mov r8, [rbp-128]               # pass
    mov rdi, [rbp-48]               # in
    mov rbx, [rdi+8]                # seed
    movsd xmm1, [rdi+16]            # factor
    lea r10, [r8+rbx+1]             # pass + seed + 1

    cmp qword ptr [rbp-120], 0      # flags == 0 (selective)?
    jne .Lr_b1_full

    # Part B1 (selective: flags == 0) — scan L2-resident ctrl[n], skip ~75% inactive rows.
    imul r9, r8, 11                 # pass * 11
    xor ecx, ecx
.p2align 4
.Lr_b1s_loop:
    movzx eax, byte ptr [r13+rcx]
    test al, 1
    jz .Lr_b1s_next
    movsd xmm0, [r14+rcx*8]
    addsd xmm0, xmm1
    movsd [r14+rcx*8], xmm0
    lea rdx, [rcx+r10]              # idx + 1 + pass + seed
    test dl, 7
    jz .Lr_b1s_toggle
    test al, 2
    jz .Lr_b1s_next
    lea rsi, [rcx+rcx*2]
    shl rsi, 3
    add [r15+rsi+16], r8            # bonus += pass
    jmp .Lr_b1s_next
.Lr_b1s_toggle:
    xor al, 2
    mov [r13+rcx], al
    test al, 2
    jz .Lr_b1s_next
    lea rsi, [rcx+rcx*2]
    shl rsi, 3
    mov rdx, [r15+rsi]              # id
    add rdx, r9                     # id + pass * 11
    mov [r15+rsi+16], rdx
.Lr_b1s_next:
    inc rcx
    cmp rcx, r12
    jb .Lr_b1s_loop
    jmp .Lr_b2

    # Part B1 (full: flags == 1) — update active and inactive rows.
.Lr_b1_full:
    imul r9, r8, 11                 # pass * 11
    imul rdi, r8, 7                 # pass * 7
    xor ecx, ecx
    mov r11, r15                    # core cursor
.p2align 4
.Lr_b1f_loop:
    movzx eax, byte ptr [r13+rcx]
    movsd xmm0, [r14+rcx*8]
    lea rdx, [rcx+r10]
    test al, 1
    jz .Lr_b1f_inact
    addsd xmm0, xmm1
    movsd [r14+rcx*8], xmm0
    test dl, 7
    jz .Lr_b1f_act_tog
    test al, 2
    jz .Lr_b1f_next
    add [r11+16], r8
    jmp .Lr_b1f_next
.Lr_b1f_act_tog:
    xor al, 2
    mov [r13+rcx], al
    test al, 2
    jz .Lr_b1f_next
    mov rdx, [r11]
    add rdx, r9
    mov [r11+16], rdx
    jmp .Lr_b1f_next
.Lr_b1f_inact:
    subsd xmm0, xmm1
    movsd [r14+rcx*8], xmm0
    test dl, 7
    jz .Lr_b1f_in_tog
    test al, 2
    jz .Lr_b1f_next
    sub [r11+16], r8
    jmp .Lr_b1f_next
.Lr_b1f_in_tog:
    xor al, 2
    mov [r13+rcx], al
    test al, 2
    jz .Lr_b1f_next
    mov rdx, [r11]
    sub rdx, rdi
    mov [r11+16], rdx
.Lr_b1f_next:
    add r11, 24
    inc rcx
    cmp rcx, r12
    jb .Lr_b1f_loop

    # Part B2: indexed partner dependency pass (i = 1..n, in-place sequential).
    # Registers: rsi = idx (0..n-1), r10 = seed + pass + 1, r12 = n, r13 = ctrl, r15 = core.
    # For non-power-of-2: cl = rec_shift, r9 = rec_M. For power-of-2: r9 = n - 1.
.Lr_b2:
    mov rbx, [rbp-120]              # flags (0 = selective, 1 = full)
    xor esi, esi                    # idx = 0
    mov rax, [rbp-96]               # rec_M
    test rax, rax
    jz .Lr_b2_pow2
    mov r9, rax                     # r9 = rec_M
    mov rcx, [rbp-104]              # cl = rec_shift
.p2align 4
.Lr_b2_rec_loop:
    test bl, 1
    jnz .Lr_b2_rec_go
    test byte ptr [r13+rsi], 1
    jz .Lr_b2_rec_next
.Lr_b2_rec_go:
    lea r14, [rsi+rsi*2]
    shl r14, 3
    add r14, r15                    # r14 = &core[idx]
    imul rax, [r14+8], 131
    add rax, rsi
    add rax, r10                    # mix = weight*131 + (idx+1) + seed + pass
    btr rax, 63                     # nonneg(mix)
    mov rdi, rax                    # save nonneg(mix)
    mul r9                          # rdx:rax = nonneg(mix) * rec_M
    shr rdx, cl                     # q = nonneg(mix) / n
    imul rdx, r12                   # q * n
    sub rdi, rdx                    # j_idx = nonneg(mix) % n
    lea rdx, [rdi+rdi*2]
    shl rdx, 3
    add rdx, r15                    # rdx = &core[j_idx]
    mov r8, [rdx]                   # j_id
    mov rax, [rdx+8]                # j_weight
    xor r11d, r11d
    test byte ptr [r13+rdi], 2
    cmovnz r11, [rdx+16]            # jb
    and eax, 63
    mov rdx, r11
    and edx, 31
    add rax, rdx
    add rax, [rbp-128]              # + pass
    add [r14+8], rax                # core[idx].weight
    and r8d, 255
    add r8, r11
    add [r14], r8                   # core[idx].id
.Lr_b2_rec_next:
    inc rsi
    cmp rsi, r12
    jb .Lr_b2_rec_loop
    jmp .Lr_b2_done

.Lr_b2_pow2:
    mov r9, [rbp-104]               # mask = n - 1
    mov rcx, [rbp-128]              # pass
.p2align 4
.Lr_b2_p2_loop:
    test bl, 1
    jnz .Lr_b2_p2_go
    test byte ptr [r13+rsi], 1
    jz .Lr_b2_p2_next
.Lr_b2_p2_go:
    lea r14, [rsi+rsi*2]
    shl r14, 3
    add r14, r15                    # r14 = &core[idx]
    imul rax, [r14+8], 131
    add rax, rsi
    add rax, r10
    and rax, r9                     # j_idx = nonneg(mix) & (n - 1) (since n-1 < 2^58)
    lea rdx, [rax+rax*2]
    shl rdx, 3
    add rdx, r15                    # rdx = &core[j_idx]
    mov r8, [rdx]                   # j_id
    mov rdi, [rdx+8]                # j_weight
    xor r11d, r11d
    test byte ptr [r13+rax], 2
    cmovnz r11, [rdx+16]            # jb
    and edi, 63
    mov rax, r11
    and eax, 31
    add rdi, rax
    add rdi, rcx                    # + pass
    add [r14+8], rdi                # core[idx].weight
    and r8d, 255
    add r8, r11
    add [r14], r8                   # core[idx].id
.Lr_b2_p2_next:
    inc rsi
    cmp rsi, r12
    jb .Lr_b2_p2_loop

.Lr_b2_done:
    mov r14, [rbp-80]               # restore scale_ptr
    mov rax, [rbp-128]
    inc rax
    mov [rbp-128], rax
    cmp rax, [rbp-112]
    jbe .Lr_pass_loop

    # Phase C: strict ascending i = 1..n digest + probe + clean munmap.
    xor eax, eax                    # sum_id
    xor edx, edx                    # sum_weight
    xor r8d, r8d                    # sum_bonus
    xor r9d, r9d                    # bonus_count
    xor r10d, r10d                  # active_count
    xorpd xmm0, xmm0                # sum_scale = +0.0
    xor ecx, ecx                    # idx = 0
    mov r11, r15                    # core cursor
.p2align 4
.Lr_phaseC:
    add rax, [r11]
    add rdx, [r11+8]
    addsd xmm0, [r14+rcx*8]
    movzx ebx, byte ptr [r13+rcx]
    mov edi, ebx
    and edi, 1
    add r10, rdi
    shr ebx, 1
    add r9, rbx
    xor esi, esi
    test bl, bl
    cmovnz rsi, [r11+16]
    add r8, rsi
    add r11, 24
    inc rcx
    cmp rcx, r12
    jb .Lr_phaseC

    mov rdi, [rbp-56]               # out
    mov [rdi], rax
    mov [rdi+8], rdx
    mov [rdi+16], r8
    mov [rdi+24], r9
    mov [rdi+32], r10
    movsd [rdi+40], xmm0

    # Probe
    mov rsi, [rbp-48]               # in
    mov rax, [rsi+24]               # probe
    dec rax
    cmp rax, r12
    jae .Lr_probe_absent
    lea rdx, [rax+rax*2]
    shl rdx, 3
    add rdx, r15
    mov r8, [rdx]
    mov [rdi+48], r8
    mov r9, [rdx+8]
    mov [rdi+56], r9
    movsd xmm1, [r14+rax*8]
    movsd [rdi+64], xmm1
    movzx ecx, byte ptr [r13+rax]
    mov r10d, ecx
    and r10d, 1                     # probe_active
    shr ecx, 1                      # probe_bonus_present
    xor r11d, r11d
    test ecx, ecx
    cmovnz r11, [rdx+16]            # probe_bonus
    mov [rdi+72], r11
    shl r10d, 8
    shl ecx, 16
    or r10d, ecx
    or r10d, 1                      # probe_present = 1, pad[0..4] = 0
    mov [rdi+80], r10
    jmp .Lr_release

.Lr_probe_absent:
    xor eax, eax
    mov [rdi+48], rax
    mov [rdi+56], rax
    mov [rdi+64], rax
    mov [rdi+72], rax
    mov [rdi+80], rax

.Lr_release:
    mov rdi, [rbp-64]
    test rdi, rdi
    jz .Lr_ok_epilogue
    mov rsi, [rbp-72]
    mov eax, 11                     # __NR_munmap
    syscall

.Lr_ok_epilogue:
    lea rsp, [rbp-40]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    xor eax, eax
    ret

.Lr_oom:
    lea rsp, [rbp-40]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    mov eax, 3
    ret

.Lr_zero:
    xor eax, eax
    mov [rsi], rax
    mov [rsi+8], rax
    mov [rsi+16], rax
    mov [rsi+24], rax
    mov [rsi+32], rax
    mov [rsi+40], rax
    mov [rsi+48], rax
    mov [rsi+56], rax
    mov [rsi+64], rax
    mov [rsi+72], rax
    mov [rsi+80], rax
    ret

.Lr_overflow:
    mov eax, 1
    ret

.Lr_bad_args:
    mov eax, 2
    ret

# ==============================================================================
# record_churn(const ChurnIn *in [%rdi], ChurnOut *out [%rsi])
# Zero syscalls, 100% register-resident scalar replacement.
# ==============================================================================
.p2align 6
record_churn:
    cmp dword ptr [rdi+24], 1       # mode > 1?
    ja .Lc_bad_args
    mov rax, [rdi]                  # n
    test rax, rax
    jz .Lc_zero

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15

    mov r12, rax                    # n
    mov r8, [rdi+8]                 # seed
    mov rbp, r8                     # prev = seed
    movsd xmm1, [rdi+16]            # factor
    mov eax, [rdi+24]               # mode
    mov r15, rsi                    # out

    xor r9d, r9d                    # sum_int
    xor r10d, r10d                  # bonus_count
    xor r11d, r11d                  # active_count
    xorpd xmm0, xmm0                # sum_scale = +0.0
    xorpd xmm2, xmm2                # last_scale = +0.0
    movabs r13, 0x5851f42d4c957f2d  # K
    movabs r14, 0x8421084210842109  # M31 = ceil(2^68 / 31)
    mov ebx, 1                      # i = 1

    test eax, eax
    jnz .Lc_mode1

.p2align 4
.Lc_mode0:
    mov rax, rbx
    xor rax, rbp                    # i ^ prev
    imul rax, r13
    add rax, r8                     # m = (i ^ prev) * K + seed
    mov rcx, rax                    # rcx = m
    btr rax, 63                     # nonneg(m)
    mov rsi, rax
    mul r14
    shr rdx, 4
    imul rdx, rdx, 31
    sub rsi, rdx
    inc rsi                         # rsi = weight (1..31)

    cvtsi2sd xmm2, rsi
    mulsd xmm2, xmm1                # scale = f64(weight) * factor

    mov edi, ebp
    and edi, 255
    add rdi, rbx                    # rdi = id = i + (prev & 255)

    # active = (m >> 6) & 1; bonus_present = (((m >> 7) & 3) == 0)
    mov rax, rcx
    shr rax, 7
    test al, 3
    sete dl                         # dl = bonus_present (0/1)
    movzx edx, dl
    lea rax, [rsi+rsi*2]
    add rax, rdi                    # rax = initial bonus = id + weight * 3

    test cl, 64                     # active == 1?
    jz .Lc_m0_acc
    addsd xmm2, xmm1                # scale += factor
    inc r11                         # active_count += 1
    test edx, edx
    jz .Lc_m0_no_b
    add rax, rsi                    # bonus += weight
    jmp .Lc_m0_acc
.Lc_m0_no_b:
    test sil, 3                     # (weight & 3) == 0?
    jnz .Lc_m0_acc
    mov edx, 1                      # bonus_present = 1
    lea rax, [rsi+rsi*4]            # bonus = weight * 5
.Lc_m0_acc:
    add r10, rdx                    # bonus_count += bonus_present
    xor ecx, ecx
    test edx, edx
    cmovz rax, rcx                  # bval = bonus_present ? bonus : 0
    imul rdx, rsi, 7                # weight * 7
    add rdi, rdx
    add rdi, rax                    # contrib = id + weight*7 + bval
    add r9, rdi                     # sum_int += contrib
    add rbp, rdi                    # prev += contrib
    addsd xmm0, xmm2                # sum_scale += scale
    inc rbx
    cmp rbx, r12
    jbe .Lc_mode0
    jmp .Lc_done

.p2align 4
.Lc_mode1:
    mov rax, rbx
    xor rax, rbp
    imul rax, r13
    add rax, r8                     # m
    mov rcx, rax
    btr rax, 63                     # nonneg(m)
    mov rsi, rax
    mul r14
    shr rdx, 4
    imul rdx, rdx, 31
    sub rsi, rdx
    inc rsi                         # rsi = weight (1..31)

    cvtsi2sd xmm2, rsi
    mulsd xmm2, xmm1                # scale

    mov edi, ebp
    and edi, 255
    add rdi, rbx                    # rdi = id

    mov rax, rcx
    shr rax, 7
    test al, 3
    sete dl                         # dl = bonus_present
    movzx edx, dl
    lea rax, [rsi+rsi*2]
    add rax, rdi                    # initial bonus = id + weight * 3

    test cl, 64                     # active == 1?
    jz .Lc_m1_inact
    addsd xmm2, xmm1                # scale += factor
    inc r11                         # active_count += 1
    xor edx, 1                      # toggle bonus_present
    jz .Lc_m1_acc                   # was 1 -> now 0 (cleared)
    mov rax, rdi
    sub rax, rsi                    # bonus = id - weight
    jmp .Lc_m1_acc
.Lc_m1_inact:
    subsd xmm2, xmm1                # scale -= factor
    test sil, 1                     # active = ((weight & 1) == 0)
    sete cl
    movzx ecx, cl
    add r11, rcx
.Lc_m1_acc:
    add r10, rdx                    # bonus_count += bonus_present
    xor ecx, ecx
    test edx, edx
    cmovz rax, rcx                  # bval
    imul rdx, rsi, 7
    add rdi, rdx
    add rdi, rax                    # contrib
    add r9, rdi
    add rbp, rdi
    addsd xmm0, xmm2
    inc rbx
    cmp rbx, r12
    jbe .Lc_mode1

.Lc_done:
    mov [r15], r9
    mov [r15+8], r10
    mov [r15+16], r11
    movsd [r15+24], xmm0
    movsd [r15+32], xmm2
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    xor eax, eax
    ret

.Lc_zero:
    xor eax, eax
    mov [rsi], rax
    mov [rsi+8], rax
    mov [rsi+16], rax
    mov [rsi+24], rax
    mov [rsi+32], rax
    ret

.Lc_bad_args:
    mov eax, 2
    ret

.section .note.GNU-stack,"",@progbits
