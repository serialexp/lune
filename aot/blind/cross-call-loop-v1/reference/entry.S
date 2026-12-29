# Handwritten x86-64-v3 (AVX2 + BMI2 + CMOV) freestanding reference for cross-call-loop-v1.
# Zero external dependencies, zero syscalls, zero writable static data, vzeroupper on all YMM paths.
.intel_syntax noprefix

.section .rodata
.align 32
.Lidx_init:
    .quad 1, 2, 3, 4
.Lidx_step:
    .quad 4, 4, 4, 4
.Lsign_mask:
    .quad 0x8000000000000000, 0x8000000000000000
.Lgold_mul:
    .quad 0x9e3779b185ebca87

.text

# ---------------------------------------------------------------------------
# Internal helper: precompute unsigned reciprocal for |d| >= 2 (non-pow2).
# Input:  rdi = d (signed i64, d != 0)
# Output: rax = magic M (0 if |d| is pow2 or d == INT64_MIN)
#         rcx = shift l (for pow2: trailing zeros; for non-pow2: bsr(|d|))
#         rdx = abs_d (unsigned |d|)
#         r8  = kind: 0 = |d|==1, 1 = pow2 >= 2, 2 = non-pow2, 3 = INT64_MIN
# Clobbers: rax, rcx, rdx, r8, r9
# ---------------------------------------------------------------------------
.p2align 4
.Lprep_div:
    mov rax, rdi
    mov rdx, 0x8000000000000000
    cmp rax, rdx
    je .Lpd_min
    cqo
    xor rax, rdx
    sub rax, rdx                # rax = |d|
    mov rdx, rax
    cmp rdx, 1
    je .Lpd_one
    lea r9, [rdx - 1]
    test rdx, r9
    jz .Lpd_pow2
    bsr rcx, rdx                # l = floor(log2(|d|))
    mov r8d, 1
    shl r8, cl                  # r8 = 1 << l < |d|
    mov r9, rdx                 # save |d|
    mov rdx, r8
    xor eax, eax
    div r9                      # rax = floor(2^(64+l) / |d|)
    inc rax                     # M = q0 + 1
    mov rdx, r9
    mov r8d, 2
    ret
.Lpd_one:
    xor eax, eax
    xor ecx, ecx
    mov r8d, 0
    ret
.Lpd_pow2:
    tzcnt rcx, rdx
    xor eax, eax
    mov r8d, 1
    ret
.Lpd_min:
    xor eax, eax
    xor ecx, ecx
    mov r8d, 3
    ret

# ---------------------------------------------------------------------------
# Internal helper: exact floor_divmod(x, d) using precomputed (M, shift, abs_d, kind).
# Input:  rdi = x (signed i64)
#         rsi = d (signed i64, != 0)
#         r8  = kind (0..3)
#         r9  = magic M
#         rcx = shift l (in cl)
#         r10 = abs_d
# Output: rax = floor_q, rdx = floor_r
# Clobbers: rax, rdx, r11, r12 (caller saves r12 if needed -> use r11 only! Save nothing!)
# Wait: avoid clobbering r12! Use rax, rdx, r11, rdi only.
# ---------------------------------------------------------------------------
.p2align 4
.Lfast_fdivmod:
    cmp r8d, 2
    je .Lff_magic
    cmp r8d, 1
    je .Lff_pow2
    cmp r8d, 0
    je .Lff_one
    # kind == 3: d == INT64_MIN
    mov rax, 0x8000000000000000
    cmp rdi, rax
    je .Lff_min_eq
    test rdi, rdi
    jle .Lff_min_nonpos
    # x > 0, d = INT64_MIN => q = -1, r = x + INT64_MIN
    lea rdx, [rdi + rax]
    mov rax, -1
    ret
.Lff_min_eq:
    mov eax, 1
    xor edx, edx
    ret
.Lff_min_nonpos:
    # x <= 0 and x > INT64_MIN => q = 0, r = x
    xor eax, eax
    mov rdx, rdi
    ret
.Lff_one:
    # d == 1 or d == -1
    test rsi, rsi
    js .Lff_neg1
    mov rax, rdi
    xor edx, edx
    ret
.Lff_neg1:
    mov rax, rdi
    neg rax                     # wraps INT64_MIN -> INT64_MIN!
    xor edx, edx
    ret
.Lff_pow2:
    # |d| = 1 << cl
    test rsi, rsi
    js .Lff_pow2_neg
    # d > 0 pow2: q = x >> cl (arith), r = x & (d - 1)
    mov rax, rdi
    sar rax, cl
    lea rdx, [r10 - 1]
    and rdx, rdi
    ret
.Lff_pow2_neg:
    # d = -(1 << cl), |d| = r10
    mov rax, rdi
    cqo
    xor rax, rdx
    sub rax, rdx                # u = |x|
    mov r11, rax
    shr rax, cl                 # uq = u >> cl
    lea rdx, [r10 - 1]
    and rdx, r11                # ur = u & (|d| - 1)
    jmp .Lff_finish_sign
.Lff_magic:
    # u = |x| (works for INT64_MIN too: u = 2^63)
    mov rax, rdi
    cqo
    xor rax, rdx
    sub rax, rdx                # rax = u = |x|
    mov r11, rax                # r11 = u
    mul r9                      # rdx = mulhi(u, M)
    shr rdx, cl                 # rdx = uq = floor(u / |d|)
    mov rax, rdx                # rax = uq
    imul rdx, r10               # rdx = uq * |d|
    sub r11, rdx                # r11 = ur = u - uq * |d|
    mov rdx, r11                # rdx = ur
.Lff_finish_sign:
    # Here: rax = uq, rdx = ur, rdi = x, rsi = d
    # Check if x and d have same sign: (x ^ d) >= 0
    mov r11, rdi
    xor r11, rsi
    js .Lff_diff_sign
    # Same sign: q = uq; r = (x < 0) ? -ur : ur
    test rdi, rdi
    jns .Lff_ret
    neg rdx
.Lff_ret:
    ret
.Lff_diff_sign:
    # Different signs: if ur == 0 => q = -uq, r = 0
    # otherwise => q = -uq - 1, r = d + ((x < 0) ? -ur : ur)
    neg rax                     # -uq
    test rdx, rdx
    jz .Lff_ret
    dec rax                     # -uq - 1
    test rdi, rdi
    jns .Lff_ds_pos_x
    neg rdx                     # rt = -ur
.Lff_ds_pos_x:
    add rdx, rsi                # r = rt + d
    ret

# ---------------------------------------------------------------------------
# Export 1: uint32_t loop_int_pipeline(const LoopIntIn *in, LoopIntOut *out)
# LoopIntIn offsets:
#   0: src, 8: aux, 16: dst, 24: mul, 32: add, 40: divisor,
#   48: clamp_lo, 56: clamp_hi, 64: init_acc,
#   72: n (u32), 76: passes (u32), 80: mode (u32), 84: div_kind (u32)
# LoopIntOut offsets:
#   0: main_sum, 8: aux_sum, 16: final_acc, 24: completed, 28: fault_pass
# ---------------------------------------------------------------------------
.globl loop_int_pipeline
.type loop_int_pipeline, @function
.p2align 6
loop_int_pipeline:
    test rdi, rdi
    jz .Lint_bad
    test rsi, rsi
    jz .Lint_bad
    mov eax, [rdi + 72]         # n
    cmp eax, 262144
    ja .Lint_bad
    mov edx, [rdi + 76]         # passes
    test edx, edx
    jz .Lint_bad
    cmp edx, 64
    ja .Lint_bad
    mov rcx, rax
    imul rcx, rdx
    cmp rcx, 4194304
    ja .Lint_bad
    mov ecx, [rdi + 80]         # mode
    cmp ecx, 2
    ja .Lint_bad
    test eax, eax
    jz .Lint_ptrs_ok
    cmp qword ptr [rdi], 0      # src
    je .Lint_bad
    cmp qword ptr [rdi + 16], 0 # dst
    je .Lint_bad
.Lint_ptrs_ok:
    mov r8d, [rdi + 84]         # div_kind
    cmp ecx, 0
    je .Lint_chk_affine
    cmp ecx, 1
    je .Lint_chk_rec
    # mode == 2 (floordiv)
    cmp r8d, 2
    ja .Lint_bad
    cmp r8d, 2
    jne .Lint_valid
    test eax, eax
    jz .Lint_valid
    cmp qword ptr [rdi + 8], 0  # aux
    je .Lint_bad
    jmp .Lint_valid
.Lint_chk_affine:
    cmp r8d, 1
    ja .Lint_bad
    jmp .Lint_valid
.Lint_chk_rec:
    test r8d, r8d
    jnz .Lint_bad
    mov r9, [rdi + 48]          # clamp_lo
    cmp r9, [rdi + 56]          # clamp_hi
    jg .Lint_bad

.Lint_valid:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56

    mov r12, rdi                # in
    mov r13, rsi                # out
    mov ebx, [r12 + 72]         # n (zero-extended in rbx)
    mov ebp, [r12 + 76]         # passes
    mov eax, [r12 + 80]         # mode
    cmp eax, 1
    je .Lint_recurrence
    cmp eax, 2
    je .Lint_floordiv

    # ---- MODE 0: LOOP_INT_AFFINE ----
    test ebx, ebx
    jz .Lint_affine_zero
    mov r14, [r12]              # src
    mov r15, [r12 + 16]         # dst
    mov rax, r15
    sub rax, r14                # unsigned (dst - src)
    # 4-wide AVX2 is safe iff dst == src (rax == 0) or rax >= 32
    test rax, rax
    jz .Lint_aff_vec_ok
    cmp rax, 32
    jb .Lint_aff_scalar_passes

.Lint_aff_vec_ok:
    mov eax, [r12 + 84]         # narrow_hint
    vpbroadcastq ymm2, [r12 + 24]   # mul
    vpsrlq ymm4, ymm2, 32           # hi32(mul)
    xor r10d, r10d                  # pass p = 0
.Lint_aff_vpass:
    mov rdx, [r12 + 32]         # add
    add rdx, r10                # step_add = add + p
    vmovq xmm3, rdx
    vpbroadcastq ymm3, xmm3     # step_add
    mov r8, r14                 # src ptr
    mov r9, r15                 # dst ptr
    mov rcx, rbx                # remaining
    cmp rcx, 4
    jb .Lint_aff_vtail
    test eax, eax
    jnz .Lint_aff_narrow_loop
    # Full 64x64->64 AVX2 loop
.p2align 4
.Lint_aff_wide_loop:
    vmovdqu ymm0, [r8]
    vpsrlq ymm1, ymm0, 32
    vpmuludq ymm5, ymm0, ymm2   # lo(x)*lo(mul)
    vpmuludq ymm6, ymm0, ymm4   # lo(x)*hi(mul)
    vpmuludq ymm7, ymm1, ymm2   # hi(x)*lo(mul)
    vpaddq ymm6, ymm6, ymm7
    vpsllq ymm6, ymm6, 32
    vpaddq ymm0, ymm5, ymm6
    vpaddq ymm0, ymm0, ymm3
    vmovdqu [r9], ymm0
    add r8, 32
    add r9, 32
    sub rcx, 4
    cmp rcx, 4
    jae .Lint_aff_wide_loop
    jmp .Lint_aff_vtail
.p2align 4
.Lint_aff_narrow_loop:
    vmovdqu ymm0, [r8]
    vpmuldq ymm0, ymm0, ymm2    # exact signed 32x32->64!
    vpaddq ymm0, ymm0, ymm3
    vmovdqu [r9], ymm0
    add r8, 32
    add r9, 32
    sub rcx, 4
    cmp rcx, 4
    jae .Lint_aff_narrow_loop
.Lint_aff_vtail:
    test rcx, rcx
    jz .Lint_aff_vpass_next
    mov r11, [r12 + 24]         # mul
.Lint_aff_vtail_loop:
    mov rsi, [r8]
    imul rsi, r11
    add rsi, rdx
    mov [r9], rsi
    add r8, 8
    add r9, 8
    dec rcx
    jnz .Lint_aff_vtail_loop
.Lint_aff_vpass_next:
    inc r10
    cmp r10, rbp
    jb .Lint_aff_vpass
    jmp .Lint_sum_dst

.Lint_aff_scalar_passes:
    mov r11, [r12 + 24]         # mul
    xor r10d, r10d              # p = 0
.Lint_aff_spass:
    mov rdx, [r12 + 32]
    add rdx, r10                # step_add
    mov r8, r14
    mov r9, r15
    mov rcx, rbx
.p2align 4
.Lint_aff_sloop:
    mov rax, [r8]
    imul rax, r11
    add rax, rdx
    mov [r9], rax
    add r8, 8
    add r9, 8
    dec rcx
    jnz .Lint_aff_sloop
    inc r10
    cmp r10, rbp
    jb .Lint_aff_spass
    jmp .Lint_sum_dst

.Lint_affine_zero:
    xor eax, eax
    mov [r13], rax
    mov [r13 + 8], rax
    mov [r13 + 16], rax
    mov [r13 + 24], rax
    jmp .Lint_done_ok

    # ---- MODE 1: LOOP_INT_RECURRENCE ----
.Lint_recurrence:
    mov r14, [r12 + 64]         # acc = init_acc
    test ebx, ebx
    jz .Lint_rec_zero
    mov rdi, [r12 + 40]         # divisor
    test rdi, rdi
    jz .Lint_rec_div0
    call .Lprep_div             # rax=M, rcx=shift, rdx=abs_d, r8=kind
    mov [rsp], rax              # save M
    mov [rsp + 8], rcx          # save shift
    mov [rsp + 16], rdx         # save abs_d
    mov [rsp + 24], r8          # save kind
    mov rsi, [r12 + 40]         # d
    mov r15, [r12 + 48]         # clamp_lo
    mov [rsp + 32], rbp         # passes
    xor ebp, ebp                # p = 0
.Lint_rec_pass:
    mov [rsp + 40], rbp
    mov r9, [rsp]               # M
    mov rcx, [rsp + 8]          # shift
    mov r10, [rsp + 16]         # abs_d
    mov r8, [rsp + 24]          # kind
    mov rbp, [r12]              # src_ptr
    mov [rsp + 48], rbx         # n
    xor rbx, rbx                # i = 0
.p2align 4
.Lint_rec_loop:
    mov rdi, r14                # acc
    imul rdi, [r12 + 24]        # acc * mul
    add rdi, [rbp + rbx * 8]    # + src[i]
    add rdi, [r12 + 32]         # + add
    call .Lfast_fdivmod         # rdx = floor_r
    cmp rdx, r15                # < clamp_lo?
    cmovl rdx, r15
    mov rax, [r12 + 56]         # clamp_hi
    cmp rdx, rax                # > clamp_hi?
    cmovg rdx, rax
    mov rax, [r12 + 16]         # dst
    mov [rax + rbx * 8], rdx
    mov r14, rdx
    inc rbx
    cmp rbx, [rsp + 48]
    jb .Lint_rec_loop
    mov rbx, [rsp + 48]
    mov rbp, [rsp + 40]
    inc rbp
    cmp rbp, [rsp + 32]
    jb .Lint_rec_pass
    mov [r13 + 16], r14         # final_acc
    mov r15, [r12 + 16]         # dst for sum
    jmp .Lint_sum_dst_keep_acc

.Lint_rec_zero:
    xor eax, eax
    mov [r13], rax
    mov [r13 + 8], rax
    mov [r13 + 16], r14
    mov [r13 + 24], rax
    jmp .Lint_done_ok

.Lint_rec_div0:
    xor eax, eax
    mov [r13], rax
    mov [r13 + 8], rax
    mov [r13 + 16], r14
    mov [r13 + 24], rax         # completed=0, fault_pass=0
    mov eax, 2                  # LOOP_DIV_ZERO
    jmp .Lint_epilogue

    # ---- MODE 2: LOOP_INT_FLOORDIV ----
.Lint_floordiv:
    xor eax, eax
    mov [r13 + 16], rax         # final_acc = 0
    test ebx, ebx
    jz .Lint_affine_zero
    mov eax, [r12 + 84]         # div_kind
    cmp eax, 2
    je .Lint_fdiv_array
    # div_kind == 0 (invariant) or 1 (const7)
    mov rdi, [r12 + 40]
    cmp eax, 1
    jne .Lint_fdiv_inv_chk
    mov edi, 7
.Lint_fdiv_inv_chk:
    test rdi, rdi
    jz .Lint_fdiv_inv_zero
    mov [rsp + 32], rdi         # save d
    call .Lprep_div
    mov r9, rax                 # M
    mov r10, rdx                # abs_d
    # rcx = shift, r8 = kind
    mov rsi, [rsp + 32]         # d
    xor r14d, r14d              # qsum
    xor r15d, r15d              # rsum
    mov [rsp + 40], rbp         # passes
    xor ebp, ebp                # p = 0
.Lint_fdiv_inv_pass:
    mov [rsp + 48], rbp
    xor eax, eax
    mov [rsp], rax              # i = 0
.p2align 4
.Lint_fdiv_inv_loop:
    mov rax, [rsp]              # i
    mov r11, [r12]              # src
    mov rdi, [r11 + rax * 8]
    add rdi, [rsp + 48]         # x = src[i] + p
    call .Lfast_fdivmod         # rax=q, rdx=r
    mov r11, [rsp]              # i
    mov rdi, [r12 + 16]         # dst
    mov [rdi + r11 * 8], rax
    add r14, rax                # qsum += q
    inc r11                     # i + 1
    imul rdx, r11               # r * (i + 1)
    add r15, rdx                # rsum += r * (i + 1)
    mov [rsp], r11
    cmp r11, rbx
    jb .Lint_fdiv_inv_loop
    mov rbp, [rsp + 48]
    inc rbp
    cmp rbp, [rsp + 40]
    jb .Lint_fdiv_inv_pass
    mov [r13], r14
    mov [r13 + 8], r15
    mov [r13 + 24], ebx
    mov dword ptr [r13 + 28], 0
    jmp .Lint_done_ok

.Lint_fdiv_inv_zero:
    xor eax, eax
    mov [r13], rax
    mov [r13 + 8], rax
    mov [r13 + 16], rax
    mov [r13 + 24], rax
    mov eax, 2
    jmp .Lint_epilogue

.Lint_fdiv_array:
    xor r14d, r14d              # qsum
    xor r15d, r15d              # rsum
    mov [rsp + 40], rbp         # passes
    xor ebp, ebp                # p = 0
.Lint_fdiv_arr_pass:
    xor r8d, r8d                # i = 0
.p2align 4
.Lint_fdiv_arr_loop:
    mov r9, [r12 + 8]           # aux
    mov rcx, [r9 + r8 * 8]      # d = aux[i]
    test rcx, rcx
    jz .Lint_fdiv_arr_zero
    mov r10, [r12]              # src
    mov rax, [r10 + r8 * 8]
    add rax, rbp                # x = src[i] + p
    mov r11, 0x8000000000000000
    cmp rax, r11
    jne .Lint_fdiv_arr_idiv
    cmp rcx, -1
    jne .Lint_fdiv_arr_idiv
    # INT64_MIN / -1 => q = INT64_MIN, r = 0
    xor edx, edx
    jmp .Lint_fdiv_arr_store
.Lint_fdiv_arr_idiv:
    cqo
    idiv rcx                    # rax=qt, rdx=rt
    test rdx, rdx
    jz .Lint_fdiv_arr_store
    mov r11, rdx
    xor r11, rcx
    jns .Lint_fdiv_arr_store
    dec rax
    add rdx, rcx
.Lint_fdiv_arr_store:
    mov r10, [r12 + 16]         # dst
    mov [r10 + r8 * 8], rax
    add r14, rax
    inc r8
    imul rdx, r8
    add r15, rdx
    cmp r8, rbx
    jb .Lint_fdiv_arr_loop
    inc rbp
    cmp rbp, [rsp + 40]
    jb .Lint_fdiv_arr_pass
    mov [r13], r14
    mov [r13 + 8], r15
    mov [r13 + 24], ebx
    mov dword ptr [r13 + 28], 0
    jmp .Lint_done_ok

.Lint_fdiv_arr_zero:
    mov [r13], r14
    mov [r13 + 8], r15
    mov qword ptr [r13 + 16], 0
    mov [r13 + 24], r8d
    mov [r13 + 28], ebp
    mov eax, 2
    jmp .Lint_epilogue

    # ---- AVX2 wrapping u64 main_sum & aux_sum over dst[0..n-1] ----
.Lint_sum_dst:
    mov qword ptr [r13 + 16], 0
.Lint_sum_dst_keep_acc:
    vpxor ymm0, ymm0, ymm0          # main_sum vec
    vpxor ymm1, ymm1, ymm1          # aux_sum vec
    vmovdqa ymm2, [rip + .Lidx_init]
    vmovdqa ymm3, [rip + .Lidx_step]
    mov r8, r15                     # dst
    mov rcx, rbx
    cmp rcx, 4
    jb .Lint_sum_reduce
.p2align 4
.Lint_sum_vloop:
    vmovdqu ymm4, [r8]              # u
    vpaddq ymm0, ymm0, ymm4
    # u * idx (idx < 2^32 => hi32(idx) == 0)
    vpsrlq ymm5, ymm4, 32           # hi32(u)
    vpmuludq ymm6, ymm4, ymm2       # lo(u) * idx
    vpmuludq ymm5, ymm5, ymm2       # hi(u) * idx
    vpsllq ymm5, ymm5, 32
    vpaddq ymm6, ymm6, ymm5
    vpaddq ymm1, ymm1, ymm6
    vpaddq ymm2, ymm2, ymm3
    add r8, 32
    sub rcx, 4
    cmp rcx, 4
    jae .Lint_sum_vloop
.Lint_sum_reduce:
    # Horizontal sum ymm0 -> r14, ymm1 -> r15
    vextracti128 xmm4, ymm0, 1
    vpaddq xmm0, xmm0, xmm4
    vpsrldq xmm4, xmm0, 8
    vpaddq xmm0, xmm0, xmm4
    vmovq r14, xmm0

    vextracti128 xmm5, ymm1, 1
    vpaddq xmm1, xmm1, xmm5
    vpsrldq xmm5, xmm1, 8
    vpaddq xmm1, xmm1, xmm5
    vmovq r15, xmm1

    vmovq r9, xmm2                  # next 1-based index
    vzeroupper
    test rcx, rcx
    jz .Lint_sum_store
.Lint_sum_tail:
    mov rax, [r8]
    add r14, rax
    imul rax, r9
    add r15, rax
    add r8, 8
    inc r9
    dec rcx
    jnz .Lint_sum_tail
.Lint_sum_store:
    mov [r13], r14
    mov [r13 + 8], r15
    mov [r13 + 24], ebx
    mov dword ptr [r13 + 28], 0
.Lint_done_ok:
    xor eax, eax
.Lint_epilogue:
    vzeroupper
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
.Lint_bad:
    mov eax, 1
    ret
.size loop_int_pipeline, .-loop_int_pipeline

# ---------------------------------------------------------------------------
# Export 2: uint32_t loop_fp_blend(const LoopFpIn *in, LoopFpOut *out)
# LoopFpIn offsets:
#   0: a, 8: b, 16: c, 24: dst, 32: alpha, 40: beta, 48: lo, 56: hi, 64: init_sum,
#   72: n (u32), 76: passes (u32), 80: mode (u32), 84: pad (u32)
# LoopFpOut offsets:
#   0: ordered_sum, 8: bit_sum, 16: bit_xor, 24: count
# ---------------------------------------------------------------------------
.globl loop_fp_blend
.type loop_fp_blend, @function
.p2align 6
loop_fp_blend:
    test rdi, rdi
    jz .Lfp_bad
    test rsi, rsi
    jz .Lfp_bad
    cmp dword ptr [rdi + 84], 0 # pad == 0
    jne .Lfp_bad
    mov eax, [rdi + 72]         # n
    cmp eax, 262144
    ja .Lfp_bad
    mov edx, [rdi + 76]         # passes
    test edx, edx
    jz .Lfp_bad
    cmp edx, 64
    ja .Lfp_bad
    mov rcx, rax
    imul rcx, rdx
    cmp rcx, 4194304
    ja .Lfp_bad
    mov r8d, [rdi + 80]         # mode
    cmp r8d, 2
    ja .Lfp_bad
    test eax, eax
    jz .Lfp_valid
    cmp qword ptr [rdi], 0
    je .Lfp_bad
    cmp qword ptr [rdi + 8], 0
    je .Lfp_bad
    cmp qword ptr [rdi + 16], 0
    je .Lfp_bad
    cmp qword ptr [rdi + 24], 0
    je .Lfp_bad

.Lfp_valid:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov r12, rdi                # in
    mov r13, rsi                # out
    mov ebx, [r12 + 72]         # n
    mov ebp, [r12 + 76]         # passes
    mov r14, rcx                # count = passes * n
    mov qword ptr [r13], 0      # ordered_sum = 0.0 default
    mov [r13 + 24], r14         # count
    test ebx, ebx
    jz .Lfp_empty

    mov eax, [r12 + 80]         # mode
    cmp eax, 1
    je .Lfp_ordered_sum

    # Check forward overlap of dst vs a, b, c (< 32 bytes and != 0)
    mov r15, [r12 + 24]         # dst
    mov r9, r15
    sub r9, [r12]               # dst - a
    test r9, r9
    jz .Lfp_chk_b
    cmp r9, 32
    jb .Lfp_scalar_dispatch
.Lfp_chk_b:
    mov r9, r15
    sub r9, [r12 + 8]           # dst - b
    test r9, r9
    jz .Lfp_chk_c
    cmp r9, 32
    jb .Lfp_scalar_dispatch
.Lfp_chk_c:
    mov r9, r15
    sub r9, [r12 + 16]          # dst - c
    test r9, r9
    jz .Lfp_vec_dispatch
    cmp r9, 32
    jb .Lfp_scalar_dispatch

.Lfp_vec_dispatch:
    cmp eax, 2
    je .Lfp_select_vec

    # ---- MODE 0: LOOP_FP_VECTOR_CLAMP (AVX2, NO FMA, exact NaN/-0.0 polarity) ----
    vbroadcastsd ymm4, [r12 + 32]   # alpha
    vbroadcastsd ymm5, [r12 + 40]   # beta
    vbroadcastsd ymm6, [r12 + 48]   # lo
    vbroadcastsd ymm7, [r12 + 56]   # hi
    xor r10d, r10d                  # p = 0
.Lfp_vc_pass:
    mov r8, [r12]                   # a (pass 0)
    test r10, r10
    cmovnz r8, r15                  # dst (pass > 0)
    mov r9, [r12 + 8]               # b
    mov r11, [r12 + 16]             # c
    mov rdi, r15                    # dst
    mov rcx, rbx
    cmp rcx, 4
    jb .Lfp_vc_tail
.p2align 4
.Lfp_vc_loop:
    vmulpd ymm0, ymm4, [r8]         # x * alpha
    vaddpd ymm0, ymm0, [r9]         # + b[i]
    vmulpd ymm1, ymm5, [r11]        # c[i] * beta
    vsubpd ymm0, ymm0, ymm1         # v = t2 - t3
    vcmpltpd ymm2, ymm0, ymm6       # ordered (v < lo)
    vblendvpd ymm0, ymm0, ymm6, ymm2
    vcmpltpd ymm2, ymm7, ymm0       # ordered (hi < v1)
    vblendvpd ymm0, ymm0, ymm7, ymm2
    vmovupd [rdi], ymm0
    add r8, 32
    add r9, 32
    add r11, 32
    add rdi, 32
    sub rcx, 4
    cmp rcx, 4
    jae .Lfp_vc_loop
.Lfp_vc_tail:
    test rcx, rcx
    jz .Lfp_vc_next
.Lfp_vc_tloop:
    vmulsd xmm0, xmm4, [r8]
    vaddsd xmm0, xmm0, [r9]
    vmulsd xmm1, xmm5, [r11]
    vsubsd xmm0, xmm0, xmm1
    vcomisd xmm6, xmm0              # lo > v (ordered!) => ja iff v < lo
    jbe 1f
    vmovapd xmm0, xmm6
1:  vcomisd xmm0, xmm7              # v1 > hi (ordered!) => ja iff hi < v1
    jbe 2f
    vmovapd xmm0, xmm7
2:  vmovsd [rdi], xmm0
    add r8, 8
    add r9, 8
    add r11, 8
    add rdi, 8
    dec rcx
    jnz .Lfp_vc_tloop
.Lfp_vc_next:
    inc r10
    cmp r10, rbp
    jb .Lfp_vc_pass
    jmp .Lfp_finish_bits

    # ---- MODE 2: LOOP_FP_SELECT (AVX2, exact NaN/-0.0 polarity) ----
.Lfp_select_vec:
    xor r10d, r10d
.Lfp_sv_pass:
    mov r8, [r12]
    test r10, r10
    cmovnz r8, r15
    mov r9, [r12 + 8]
    mov r11, [r12 + 16]
    mov rdi, r15
    mov rcx, rbx
    cmp rcx, 4
    jb .Lfp_sv_tail
.p2align 4
.Lfp_sv_loop:
    vmovupd ymm0, [r8]              # x
    vmovupd ymm1, [r9]              # y
    vmovupd ymm2, [r11]             # z
    vcmpltpd ymm3, ymm0, ymm1       # ordered (x < y)
    vaddpd ymm4, ymm0, ymm2         # x + z
    vsubpd ymm5, ymm1, ymm2         # y - z
    vblendvpd ymm0, ymm5, ymm4, ymm3
    vmovupd [rdi], ymm0
    add r8, 32
    add r9, 32
    add r11, 32
    add rdi, 32
    sub rcx, 4
    cmp rcx, 4
    jae .Lfp_sv_loop
.Lfp_sv_tail:
    test rcx, rcx
    jz .Lfp_sv_next
.Lfp_sv_tloop:
    vmovsd xmm0, [r8]
    vmovsd xmm1, [r9]
    vmovsd xmm2, [r11]
    vcomisd xmm1, xmm0              # y > x (ordered!) => ja iff x < y
    ja 1f
    vsubsd xmm0, xmm1, xmm2
    jmp 2f
1:  vaddsd xmm0, xmm0, xmm2
2:  vmovsd [rdi], xmm0
    add r8, 8
    add r9, 8
    add r11, 8
    add rdi, 8
    dec rcx
    jnz .Lfp_sv_tloop
.Lfp_sv_next:
    inc r10
    cmp r10, rbp
    jb .Lfp_sv_pass
    jmp .Lfp_finish_bits

    # ---- Scalar overlap-safe fallback for MODE 0 and MODE 2 ----
.Lfp_scalar_dispatch:
    cmp eax, 2
    je .Lfp_select_scalar
    vmovsd xmm4, [r12 + 32]
    vmovsd xmm5, [r12 + 40]
    vmovsd xmm6, [r12 + 48]
    vmovsd xmm7, [r12 + 56]
    xor r10d, r10d
.Lfp_sc_pass:
    mov r8, [r12]
    test r10, r10
    cmovnz r8, r15
    mov r9, [r12 + 8]
    mov r11, [r12 + 16]
    mov rdi, r15
    mov rcx, rbx
.p2align 4
.Lfp_sc_loop:
    vmulsd xmm0, xmm4, [r8]
    vaddsd xmm0, xmm0, [r9]
    vmulsd xmm1, xmm5, [r11]
    vsubsd xmm0, xmm0, xmm1
    vcomisd xmm6, xmm0
    jbe 1f
    vmovapd xmm0, xmm6
1:  vcomisd xmm0, xmm7
    jbe 2f
    vmovapd xmm0, xmm7
2:  vmovsd [rdi], xmm0
    add r8, 8
    add r9, 8
    add r11, 8
    add rdi, 8
    dec rcx
    jnz .Lfp_sc_loop
    inc r10
    cmp r10, rbp
    jb .Lfp_sc_pass
    jmp .Lfp_finish_bits

.Lfp_select_scalar:
    xor r10d, r10d
.Lfp_ss_pass:
    mov r8, [r12]
    test r10, r10
    cmovnz r8, r15
    mov r9, [r12 + 8]
    mov r11, [r12 + 16]
    mov rdi, r15
    mov rcx, rbx
.p2align 4
.Lfp_ss_loop:
    vmovsd xmm0, [r8]
    vmovsd xmm1, [r9]
    vmovsd xmm2, [r11]
    vcomisd xmm1, xmm0
    ja 1f
    vsubsd xmm0, xmm1, xmm2
    jmp 2f
1:  vaddsd xmm0, xmm0, xmm2
2:  vmovsd [rdi], xmm0
    add r8, 8
    add r9, 8
    add r11, 8
    add rdi, 8
    dec rcx
    jnz .Lfp_ss_loop
    inc r10
    cmp r10, rbp
    jb .Lfp_ss_pass
    jmp .Lfp_finish_bits

    # ---- MODE 1: LOOP_FP_ORDERED_SUM (strict left-to-right, NO FMA, NO reassoc) ----
.Lfp_ordered_sum:
    mov r15, [r12 + 24]
    vmovsd xmm3, [r12 + 64]         # acc = init_sum
    vmovsd xmm4, [r12 + 32]         # alpha
    vmovsd xmm5, [r12 + 40]         # beta
    xor r10d, r10d
.Lfp_os_pass:
    mov r8, [r12]
    mov r9, [r12 + 8]
    mov r11, [r12 + 16]
    mov rdi, r15
    mov rcx, rbx
.p2align 4
.Lfp_os_loop:
    vmulsd xmm0, xmm4, [r8]
    vaddsd xmm0, xmm0, [r9]
    vmulsd xmm1, xmm5, [r11]
    vsubsd xmm0, xmm0, xmm1
    vaddsd xmm3, xmm3, xmm0
    vmovsd [rdi], xmm3
    add r8, 8
    add r9, 8
    add r11, 8
    add rdi, 8
    dec rcx
    jnz .Lfp_os_loop
    inc r10
    cmp r10, rbp
    jb .Lfp_os_pass
    vmovsd [r13], xmm3              # out->ordered_sum

.Lfp_finish_bits:
    vzeroupper
    xor r8d, r8d                    # bit_sum
    xor r9d, r9d                    # bit_xor
    mov r10, [rip + .Lgold_mul]
    mov r11, r10                    # (i + 1) * gold_mul
    mov rdi, r15                    # dst
    mov rcx, rbx
.p2align 4
.Lfp_bit_loop:
    mov rax, [rdi]
    add r8, rax
    xor rax, r11
    xor r9, rax
    add r11, r10
    add rdi, 8
    dec rcx
    jnz .Lfp_bit_loop
    mov [r13 + 8], r8
    mov [r13 + 16], r9
    xor eax, eax
    jmp .Lfp_epilogue

.Lfp_empty:
    cmp dword ptr [r12 + 80], 1
    jne 1f
    vmovsd xmm0, [r12 + 64]
    vmovsd [r13], xmm0
1:  mov qword ptr [r13 + 8], 0
    mov qword ptr [r13 + 16], 0
    xor eax, eax
.Lfp_epilogue:
    vzeroupper
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
.Lfp_bad:
    mov eax, 1
    ret
.size loop_fp_blend, .-loop_fp_blend

# ---------------------------------------------------------------------------
# Export 3: uint32_t loop_cross_call(const LoopCallIn *in, LoopCallOut *out)
# LoopCallIn offsets:
#   0: recs, 8: params, 16: state, 24: callback,
#   32: n (u32), 36: passes (u32), 40: mode (u32), 44: pad (u32)
# LoopRecord (32 B): 0: key, 8: val, 16: weight, 24: tag (u32), 28: flags (u32)
# LoopParams (48 B): 0: scale, 8: bias, 16: divisor, 24: clamp_lo, 32: clamp_hi, 40: gain
# LoopState  (32 B): 0: acc, 8: count, 16: wsum, 24: events
# LoopCallOut(16 B): 0: digest, 8: completed (u32), 12: fault_pass (u32)
# ---------------------------------------------------------------------------
.globl loop_cross_call
.type loop_cross_call, @function
.p2align 6
loop_cross_call:
    test rdi, rdi
    jz .Lcc_bad
    test rsi, rsi
    jz .Lcc_bad
    cmp qword ptr [rdi + 8], 0      # params
    je .Lcc_bad
    cmp qword ptr [rdi + 16], 0     # state
    je .Lcc_bad
    cmp dword ptr [rdi + 44], 0     # pad
    jne .Lcc_bad
    mov eax, [rdi + 32]             # n
    cmp eax, 131072
    ja .Lcc_bad
    mov edx, [rdi + 36]             # passes
    test edx, edx
    jz .Lcc_bad
    cmp edx, 64
    ja .Lcc_bad
    mov rcx, rax
    imul rcx, rdx
    cmp rcx, 2097152
    ja .Lcc_bad
    mov r8d, [rdi + 40]             # mode
    cmp r8d, 2
    ja .Lcc_bad
    test eax, eax
    jz .Lcc_rec_ok
    cmp qword ptr [rdi], 0          # recs
    je .Lcc_bad
.Lcc_rec_ok:
    mov r9, [rdi + 24]              # callback
    cmp r8d, 2
    je .Lcc_chk_cb
    test r9, r9
    jnz .Lcc_bad
    mov r10, [rdi + 8]              # params
    mov r11, [r10 + 24]             # clamp_lo
    cmp r11, [r10 + 32]             # clamp_hi
    jg .Lcc_bad
    jmp .Lcc_valid
.Lcc_chk_cb:
    test r9, r9
    jz .Lcc_bad

.Lcc_valid:
    # 6 pushes (48 B) + sub rsp, 120 => total 168 + 8 ret = 176 = 16*11 (16-byte aligned!)
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 120

    mov r12, rdi                    # in
    mov r13, rsi                    # out
    mov ebx, [r12 + 32]             # n
    mov ebp, [r12 + 36]             # passes
    mov r14, [r12 + 8]              # params
    mov r15, [r12 + 16]             # state
    test ebx, ebx
    jz .Lcc_digest

    mov eax, [r12 + 40]             # mode
    cmp eax, 2
    je .Lcc_callback_loop
    cmp eax, 1
    je .Lcc_stateful_loop

    # ---- MODE 0: LOOP_CALL_PURE_HOIST (full invariant hoisting + scalar-replaced state) ----
    # Precompute divisor reciprocal if divisor != 0
    mov rdi, [r14 + 16]             # divisor
    test rdi, rdi
    jz .Lcc_ph_div0_prep
    call .Lprep_div
    mov [rsp], rax                  # M
    mov [rsp + 8], rcx              # shift
    mov [rsp + 16], rdx             # abs_d
    mov [rsp + 24], r8              # kind
    jmp .Lcc_ph_start
.Lcc_ph_div0_prep:
    mov qword ptr [rsp + 24], -1    # sentinel for divisor == 0
.Lcc_ph_start:
    # Hoist params into frame slots & registers
    mov rax, [r14]                  # scale
    mov [rsp + 32], rax
    mov rax, [r14 + 8]              # bias
    mov [rsp + 40], rax
    mov rax, [r14 + 16]             # divisor
    mov [rsp + 48], rax
    mov rax, [r14 + 24]             # clamp_lo
    mov [rsp + 56], rax
    mov rax, [r14 + 32]             # clamp_hi
    mov [rsp + 64], rax
    vmovsd xmm6, [r14 + 40]         # gain
    vxorpd xmm7, xmm7, xmm7         # 0.0
    vmovsd xmm5, [r15 + 16]         # state->wsum (hoisted!)
    mov [rsp + 72], rbp             # passes
    # Save state->acc in [rsp+80], count in [rsp+88], events in [rsp+96]
    mov rax, [r15]
    mov [rsp + 80], rax
    mov rax, [r15 + 8]
    mov [rsp + 88], rax
    mov rax, [r15 + 24]
    mov [rsp + 96], rax
    xor ebp, ebp                    # p = 0
.Lcc_ph_pass:
    mov r8, [r12]                   # rec ptr
    xor ecx, ecx                    # i = 0
.p2align 4
.Lcc_ph_loop:
    mov eax, [r8 + 24]              # tag
    test eax, eax
    jz .Lcc_ph_tag0
    cmp eax, 1
    je .Lcc_ph_tag1
    cmp eax, 2
    je .Lcc_ph_tag2
    cmp eax, 3
    je .Lcc_ph_tag3
    # Invalid tag > 3 -> flush state & return LOOP_BAD_ARGS
    mov rax, [rsp + 80]
    mov [r15], rax
    mov rax, [rsp + 88]
    mov [r15 + 8], rax
    vmovsd [r15 + 16], xmm5
    mov rax, [rsp + 96]
    mov [r15 + 24], rax
    mov qword ptr [r13], 0
    mov [r13 + 8], ecx
    mov [r13 + 12], ebp
    mov eax, 1
    jmp .Lcc_epilogue

.Lcc_ph_tag0:
    mov rax, [r8 + 8]               # val
    imul rax, [rsp + 32]            # * scale
    add rax, [rsp + 40]             # + bias
    mov rdx, [rsp + 56]             # clamp_lo
    cmp rax, rdx
    cmovl rax, rdx
    mov rdx, [rsp + 64]             # clamp_hi
    cmp rax, rdx
    cmovg rax, rdx
    mov [r8 + 8], rax
    add [rsp + 80], rax             # acc += v
    inc qword ptr [rsp + 96]        # events += 1
    jmp .Lcc_ph_next

.Lcc_ph_tag1:
    cmp qword ptr [rsp + 24], -1
    je .Lcc_ph_div0
    mov [rsp + 104], r8
    mov [rsp + 112], rcx
    mov rdi, [r8 + 8]
    add rdi, [rsp + 40]             # val + bias
    mov rsi, [rsp + 48]             # divisor
    mov r9, [rsp]                   # M
    mov rcx, [rsp + 8]              # shift
    mov r10, [rsp + 16]             # abs_d
    mov r8, [rsp + 24]              # kind
    call .Lfast_fdivmod             # rdx = r
    mov r8, [rsp + 104]
    mov rcx, [rsp + 112]
    mov [r8 + 8], rdx
    imul rdx, [rsp + 32]            # r * scale
    add [rsp + 80], rdx
    inc qword ptr [rsp + 96]
    jmp .Lcc_ph_next

.Lcc_ph_div0:
    mov rax, [rsp + 80]
    mov [r15], rax
    mov rax, [rsp + 88]
    mov [r15 + 8], rax
    vmovsd [r15 + 16], xmm5
    mov rax, [rsp + 96]
    mov [r15 + 24], rax
    mov qword ptr [r13], 0
    mov [r13 + 8], ecx
    mov [r13 + 12], ebp
    mov eax, 2
    jmp .Lcc_epilogue

.Lcc_ph_tag2:
    mov rax, [r8]                   # key
    mov rdx, [r8 + 8]               # val
    mov r9, rdx
    sub r9, rax                     # val - key
    mov r10, rax
    sub r10, rdx                    # key - val
    cmp rax, rdx                    # key < val?
    cmovl r10, r9
    mov rdx, [rsp + 56]
    cmp r10, rdx
    cmovl r10, rdx
    mov rdx, [rsp + 64]
    cmp r10, rdx
    cmovg r10, rdx
    mov [r8 + 8], r10
    xor [rsp + 80], r10             # acc ^= d
    inc qword ptr [rsp + 96]
    jmp .Lcc_ph_next

.Lcc_ph_tag3:
    vmulsd xmm0, xmm6, [r8 + 16]    # weight * gain
    vcomisd xmm7, xmm0              # 0.0 > w (ordered!) => ja iff w < 0.0
    jbe 1f
    vxorpd xmm0, xmm0, [rip + .Lsign_mask]
1:  vmovsd [r8 + 16], xmm0
    vaddsd xmm5, xmm5, xmm0         # wsum += w
    inc qword ptr [rsp + 88]        # count += 1
    inc qword ptr [rsp + 96]        # events += 1

.Lcc_ph_next:
    add r8, 32
    inc rcx
    cmp rcx, rbx
    jb .Lcc_ph_loop
    inc rbp
    cmp rbp, [rsp + 72]
    jb .Lcc_ph_pass

    # Flush hoisted state back
    mov rax, [rsp + 80]
    mov [r15], rax
    mov rax, [rsp + 88]
    mov [r15 + 8], rax
    vmovsd [r15 + 16], xmm5
    mov rax, [rsp + 96]
    mov [r15 + 24], rax
    jmp .Lcc_digest

    # ---- MODE 1: LOOP_CALL_STATEFUL_EFFECT (never hoist mutated params!) ----
.Lcc_stateful_loop:
    mov [rsp + 72], rbp             # passes
    vxorpd xmm7, xmm7, xmm7
    xor ebp, ebp                    # p = 0
.Lcc_sf_pass:
    mov r8, [r12]                   # rec ptr
    xor ecx, ecx                    # i = 0
.p2align 4
.Lcc_sf_loop:
    mov eax, [r8 + 24]              # tag
    test eax, eax
    jz .Lcc_sf_tag0
    cmp eax, 1
    je .Lcc_sf_tag1
    cmp eax, 2
    je .Lcc_sf_tag2
    cmp eax, 3
    je .Lcc_sf_tag3
    mov qword ptr [r13], 0
    mov [r13 + 8], ecx
    mov [r13 + 12], ebp
    mov eax, 1
    jmp .Lcc_epilogue

.Lcc_sf_tag0:
    mov rax, [r8 + 8]
    imul rax, [r14]                 # live params->scale
    add rax, [r14 + 8]              # live params->bias
    mov rdx, [r14 + 24]
    cmp rax, rdx
    cmovl rax, rdx
    mov rdx, [r14 + 32]
    cmp rax, rdx
    cmovg rax, rdx
    mov [r8 + 8], rax
    add [r15], rax
    inc qword ptr [r15 + 24]
    jmp .Lcc_sf_flags

.Lcc_sf_tag1:
    mov r9, [r14 + 16]              # live params->divisor
    test r9, r9
    jz .Lcc_sf_div0
    mov rax, [r8 + 8]
    add rax, [r14 + 8]              # val + live bias
    mov r10, 0x8000000000000000
    cmp rax, r10
    jne .Lcc_sf_idiv
    cmp r9, -1
    jne .Lcc_sf_idiv
    xor edx, edx
    jmp .Lcc_sf_t1_done
.Lcc_sf_idiv:
    cqo
    idiv r9                         # rdx = rt
    test rdx, rdx
    jz .Lcc_sf_t1_done
    mov r10, rdx
    xor r10, r9
    jns .Lcc_sf_t1_done
    add rdx, r9
.Lcc_sf_t1_done:
    mov [r8 + 8], rdx
    imul rdx, [r14]                 # r * live scale
    add [r15], rdx
    inc qword ptr [r15 + 24]
    jmp .Lcc_sf_flags

.Lcc_sf_div0:
    mov qword ptr [r13], 0
    mov [r13 + 8], ecx
    mov [r13 + 12], ebp
    mov eax, 2
    jmp .Lcc_epilogue

.Lcc_sf_tag2:
    mov rax, [r8]
    mov rdx, [r8 + 8]
    mov r9, rdx
    sub r9, rax
    mov r10, rax
    sub r10, rdx
    cmp rax, rdx
    cmovl r10, r9
    mov rdx, [r14 + 24]
    cmp r10, rdx
    cmovl r10, rdx
    mov rdx, [r14 + 32]
    cmp r10, rdx
    cmovg r10, rdx
    mov [r8 + 8], r10
    xor [r15], r10
    inc qword ptr [r15 + 24]
    jmp .Lcc_sf_flags

.Lcc_sf_tag3:
    vmovsd xmm0, [r8 + 16]
    vmulsd xmm0, xmm0, [r14 + 40]
    vcomisd xmm7, xmm0
    jbe 1f
    vxorpd xmm0, xmm0, [rip + .Lsign_mask]
1:  vmovsd [r8 + 16], xmm0
    vmovsd xmm1, [r15 + 16]
    vaddsd xmm1, xmm1, xmm0
    vmovsd [r15 + 16], xmm1
    inc qword ptr [r15 + 8]
    inc qword ptr [r15 + 24]

.Lcc_sf_flags:
    mov eax, [r8 + 28]              # flags
    test al, 1
    jz .Lcc_sf_flag2
    mov rdx, [r8]                   # key
    and rdx, 15
    sub rdx, 7
    add [r14 + 8], rdx              # params->bias += (key & 15) - 7
    xor qword ptr [r14], 1          # params->scale ^= 1
.Lcc_sf_flag2:
    test al, 2
    jz .Lcc_sf_next
    shr eax, 2
    and eax, 3
    sub rax, 1
    add [r14 + 16], rax             # params->divisor += ((flags>>2)&3) - 1
.Lcc_sf_next:
    add r8, 32
    inc rcx
    cmp rcx, rbx
    jb .Lcc_sf_loop
    inc rbp
    cmp rbp, [rsp + 72]
    jb .Lcc_sf_pass
    jmp .Lcc_digest

    # ---- MODE 2: LOOP_CALL_CALLBACK (opaque indirect call, 16-byte aligned rsp) ----
.Lcc_callback_loop:
    mov [rsp + 72], rbp             # passes
    mov rax, [r12 + 24]
    mov [rsp + 80], rax             # callback
    xor ebp, ebp                    # p = 0
.Lcc_cb_pass:
    mov [rsp + 88], rbp
    mov rbp, [r12]                  # rec ptr
    xor eax, eax
    mov [rsp + 96], rax             # i = 0
.p2align 4
.Lcc_cb_loop:
    mov rdi, rbp                    # &recs[i]
    mov rsi, r14                    # params
    mov rdx, r15                    # state
    call qword ptr [rsp + 80]       # rsp is 16-byte aligned!
    test eax, eax
    jnz .Lcc_cb_err
    add rbp, 32
    mov rcx, [rsp + 96]
    inc rcx
    mov [rsp + 96], rcx
    cmp rcx, rbx
    jb .Lcc_cb_loop
    mov rbp, [rsp + 88]
    inc rbp
    cmp rbp, [rsp + 72]
    jb .Lcc_cb_pass
    jmp .Lcc_digest

.Lcc_cb_err:
    mov qword ptr [r13], 0
    mov ecx, [rsp + 96]
    mov [r13 + 8], ecx
    mov edx, [rsp + 88]
    mov [r13 + 12], edx
    jmp .Lcc_epilogue

    # ---- Final digest ----
.Lcc_digest:
    mov r9, [rip + .Lgold_mul]
    mov rax, [r15]                  # state->acc
    mov rdx, [r15 + 8]              # state->count
    imul rdx, r9
    xor rax, rdx
    xor rax, [r15 + 16]             # bits(state->wsum)
    mov rdx, [r15 + 24]             # state->events
    movabs r10, 0xc2b2ae3d27d4eb4f
    imul rdx, r10
    xor rax, rdx
    xor rax, [r14 + 8]              # params->bias
    mov rdx, [r14]                  # params->scale
    shl rdx, 1
    xor rax, rdx
    mov rdx, [r14 + 16]             # params->divisor
    shl rdx, 2
    xor rax, rdx
    test ebx, ebx
    jz .Lcc_dig_done
    mov r8, [r12]                   # recs
    mov rcx, rbx
.p2align 4
.Lcc_dig_loop:
    imul rax, r9
    mov rdx, [r8 + 8]               # val
    xor rdx, [r8 + 16]              # bits(weight)
    add rax, rdx
    add r8, 32
    dec rcx
    jnz .Lcc_dig_loop
.Lcc_dig_done:
    mov [r13], rax
    mov [r13 + 8], ebx
    mov dword ptr [r13 + 12], 0
    xor eax, eax
.Lcc_epilogue:
    vzeroupper
    add rsp, 120
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
.Lcc_bad:
    mov eax, 1
    ret
.size loop_cross_call, .-loop_cross_call

.section .note.GNU-stack,"",@progbits
