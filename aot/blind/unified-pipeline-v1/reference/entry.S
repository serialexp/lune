# Handwritten freestanding x86-64-v3 reference for unified-pipeline-v1.
# Exports: up_record_store, up_table_sparse, up_array_stencil,
#          up_numeric_edges, up_composed_session.
# Zero CRT, zero libc, zero writable static data, <= 16 KiB .text/.rodata.
.intel_syntax noprefix
.text

.globl up_record_store, up_table_sparse, up_array_stencil
.globl up_numeric_edges, up_composed_session

# -----------------------------------------------------------------------------
# Shared Linux raw syscall helpers:
#   .Lmmap_anon(rdi=size) -> rax=ptr (or 0 on ENOMEM/error)
#   .Lmunmap_anon(rdi=ptr, rsi=size)
# -----------------------------------------------------------------------------
.Lmmap_anon:
    mov rsi, rdi
    xor edi, edi
    mov edx, 3                  # PROT_READ | PROT_WRITE
    mov r10d, 0x22              # MAP_PRIVATE | MAP_ANONYMOUS
    mov r8, -1
    xor r9d, r9d
    mov eax, 9                  # SYS_mmap
    syscall
    cmp rax, -4095
    jae .Lmmap_fail
    ret
.Lmmap_fail:
    xor eax, eax
    ret

.Lmunmap_anon:
    test rdi, rdi
    jz .Lmunmap_ret
    mov eax, 11                 # SYS_munmap
    syscall
.Lmunmap_ret:
    ret

# -----------------------------------------------------------------------------
# Shared mix64 helper: rdi = h, rsi = x -> rax = (h ^ x) * C1 + C2
# Clobbers: rax, rdx
# -----------------------------------------------------------------------------
.Lmix64:
    mov rax, rdi
    xor rax, rsi
    movabs rdx, 0x9e3779b185ebca87
    imul rax, rdx
    movabs rdx, 0x517cc1b727220a95
    add rax, rdx
    ret

# -----------------------------------------------------------------------------
# Shared sar64(rdi=a, rsi=b) -> rax
# -----------------------------------------------------------------------------
.Lsar64:
    mov rax, rdi
    cmp rsi, 63
    jge .Lsar_ge63
    test rsi, rsi
    js .Lsar_neg
    mov ecx, esi
    sar rax, cl
    ret
.Lsar_ge63:
    sar rax, 63
    ret
.Lsar_neg:
    cmp rsi, -64
    jle .Lsar_zero
    neg rsi
    mov ecx, esi
    shl rax, cl
    ret
.Lsar_zero:
    xor eax, eax
    ret

# -----------------------------------------------------------------------------
# Shared IEEE-754 pow_f64(xmm0=x, xmm1=y) -> xmm0
# Preserves all callee-saved GPRs. Clobbers caller-saved GPRs & xmm0-xmm15.
# Exact IEEE-754 special cases, exact +-0.5 & integer exponents, <= 0.6 ULP
# general fractional exponents via double-double log2 + Horner exp.
# -----------------------------------------------------------------------------
.Lpow_f64:
    vmovq rax, xmm0
    vmovq rdx, xmm1
    movabs r8, 0x7fffffffffffffff
    movabs r9, 0x7ff0000000000000
    mov r10, rax
    and r10, r8                 # |x| bits
    mov r11, rdx
    and r11, r8                 # |y| bits

    # 1. y == +-0.0 -> +1.0
    test r11, r11
    jz .Lpow_ret_one
    # 2. x == +1.0 -> +1.0
    movabs rcx, 0x3ff0000000000000
    cmp rax, rcx
    je .Lpow_ret_one
    # 3. isnan(x) || isnan(y) -> canonical qNaN
    cmp r10, r9
    ja .Lpow_ret_nan
    cmp r11, r9
    ja .Lpow_ret_nan
    # 4. y == +1.0 -> x
    cmp rdx, rcx
    je .Lpow_ret_x

    # 5. x == +-0.0
    test r10, r10
    jz .Lpow_x_zero

    # 6. isinf(y)
    cmp r11, r9
    je .Lpow_y_inf

    # 7. isinf(x)
    cmp r10, r9
    je .Lpow_x_inf

    # 8. y == +0.5
    movabs rcx, 0x3fe0000000000000
    cmp rdx, rcx
    je .Lpow_sqrt
    # 9. y == -0.5
    movabs rcx, 0xbfe0000000000000
    cmp rdx, rcx
    je .Lpow_rsqrt

    # Check if y is an integer with |y| < 2^53
    movabs rcx, 0x4340000000000000 # 2^53
    cmp r11, rcx
    jae .Lpow_huge_y
    vroundsd xmm2, xmm1, xmm1, 11  # trunc(y)
    vucomisd xmm2, xmm1
    jne .Lpow_general

    # Exact integer exponent path: rcx = |iy|, rdi = sign_res
    vcvttsd2si rsi, xmm1           # iy (signed)
    xor edi, edi                   # result sign bit = 0
    test rax, rax
    jns .Lpow_int_pos_x
    test sil, 1
    jz .Lpow_int_pos_x
    movabs rdi, 0x8000000000000000 # negative result sign
.Lpow_int_pos_x:
    mov rcx, rsi
    test rcx, rcx
    jns .Lpow_int_abs_y
    neg rcx
.Lpow_int_abs_y:
    # Only use binary squaring when |iy| <= 4096 (fast + exact); larger uses general path
    cmp rcx, 4096
    ja .Lpow_general_int
    # frexp(|x|) -> x1 in [0.5, 1.0), xe in r8d
    vmovq xmm0, r10
    xor r8d, r8d
    movabs r9, 0x0010000000000000
    cmp r10, r9
    jae .Lpow_frexp_norm
    vmulsd xmm0, xmm0, [rip+.Lc_2p54]
    sub r8d, 54
    vmovq r10, xmm0
.Lpow_frexp_norm:
    mov r9, r10
    shr r9, 52
    sub r9d, 1022
    add r8d, r9d                   # xe
    movabs r9, 0x000fffffffffffff
    and r10, r9
    movabs r9, 0x3fe0000000000000  # exponent -1 => [0.5, 1.0)
    or r10, r9
    vmovq xmm0, r10                # x1
    vmovsd xmm3, [rip+.Lc_one]     # a1 = 1.0
    xor r9d, r9d                   # ae = 0
    vmovsd xmm4, [rip+.Lc_half]
.Lpow_sq_loop:
    test rcx, rcx
    jz .Lpow_sq_done
    cmp r8d, -4096
    jl .Lpow_sq_ovf
    cmp r8d, 4096
    jg .Lpow_sq_ovf
    test cl, 1
    jz .Lpow_sq_even
    vmulsd xmm3, xmm3, xmm0
    add r9d, r8d
.Lpow_sq_even:
    vmulsd xmm0, xmm0, xmm0
    shl r8d, 1
    vucomisd xmm0, xmm4
    jae .Lpow_sq_next
    vaddsd xmm0, xmm0, xmm0
    dec r8d
.Lpow_sq_next:
    shr rcx, 1
    jmp .Lpow_sq_loop
.Lpow_sq_ovf:
    add r9d, r8d
.Lpow_sq_done:
    test rsi, rsi
    jns .Lpow_sq_scalbn
    vmovsd xmm5, [rip+.Lc_one]
    vdivsd xmm3, xmm5, xmm3
    neg r9d
.Lpow_sq_scalbn:
    vmovapd xmm0, xmm3
    mov eax, r9d
    call .Lscalbn_f64
    vmovq rax, xmm0
    or rax, rdi
    vmovq xmm0, rax
    ret

.Lpow_general_int:
    # Large integer |y| > 4096: rdi holds sign bit, r10 = |x|
    vmovq xmm0, r10
    jmp .Lpow_general_pos

.Lpow_huge_y:
    # |y| >= 2^53 => always an even integer, sign of x ignored
    xor edi, edi
    vmovq xmm0, r10
    jmp .Lpow_general_pos

.Lpow_general:
    # Non-integer y: if x < 0 -> NaN
    test rax, rax
    js .Lpow_ret_nan
    xor edi, edi
.Lpow_general_pos:
    # Compute 2^(y * log2(|x|)) with double-double accuracy, then apply sign rdi.
    # Normalize |x| = 2^e * m with m in [sqrt(0.5), sqrt(2)].
    vmovq r10, xmm0
    xor r8d, r8d
    movabs r9, 0x0010000000000000
    cmp r10, r9
    jae .Lpow_g_norm
    vmulsd xmm0, xmm0, [rip+.Lc_2p54]
    sub r8d, 54
    vmovq r10, xmm0
.Lpow_g_norm:
    mov r9, r10
    shr r9, 52
    sub r9d, 1023
    add r8d, r9d                   # e in r8d
    movabs r9, 0x000fffffffffffff
    and r10, r9
    movabs r9, 0x3ff0000000000000  # [1.0, 2.0)
    or r10, r9
    vmovq xmm0, r10                # m
    vucomisd xmm0, [rip+.Lc_sqrt2]
    jb .Lpow_g_m_ok
    vmulsd xmm0, xmm0, [rip+.Lc_half]
    inc r8d
.Lpow_g_m_ok:
    # z = (m - 1) / (m + 1), z2 = z * z
    vmovsd xmm5, [rip+.Lc_one]
    vsubsd xmm2, xmm0, xmm5        # m - 1
    vaddsd xmm3, xmm0, xmm5        # m + 1
    vdivsd xmm2, xmm2, xmm3        # z
    vmulsd xmm3, xmm2, xmm2        # z2

    # Horner poly p = z2 * (1/3 + z2 * (1/5 + ... + z2 * 1/19))
    vmovsd xmm4, [rip+.Lc_inv19]
    vmulsd xmm4, xmm4, xmm3
    vaddsd xmm4, xmm4, [rip+.Lc_inv17]
    vmulsd xmm4, xmm4, xmm3
    vaddsd xmm4, xmm4, [rip+.Lc_inv15]
    vmulsd xmm4, xmm4, xmm3
    vaddsd xmm4, xmm4, [rip+.Lc_inv13]
    vmulsd xmm4, xmm4, xmm3
    vaddsd xmm4, xmm4, [rip+.Lc_inv11]
    vmulsd xmm4, xmm4, xmm3
    vaddsd xmm4, xmm4, [rip+.Lc_inv9]
    vmulsd xmm4, xmm4, xmm3
    vaddsd xmm4, xmm4, [rip+.Lc_inv7]
    vmulsd xmm4, xmm4, xmm3
    vaddsd xmm4, xmm4, [rip+.Lc_inv5]
    vmulsd xmm4, xmm4, xmm3
    vaddsd xmm4, xmm4, [rip+.Lc_inv3]
    vmulsd xmm4, xmm4, xmm3        # p = z2 * poly

    # ln(m) as double-double: a = 2*z (exact), b = 2*z*p
    vaddsd xmm6, xmm2, xmm2        # a = 2*z
    vmulsd xmm7, xmm6, xmm4        # b = 2*z*p
    # TwoSum(a, b) -> (ln_hi=xmm2, ln_lo=xmm3)
    vaddsd xmm2, xmm6, xmm7
    vsubsd xmm8, xmm2, xmm6
    vsubsd xmm3, xmm7, xmm8

    # Multiply (ln_hi, ln_lo) by (INV_LN2_HI, INV_LN2_LO) using Dekker split
    # Split ln_hi -> (a_hi, a_lo) via c = 2^27 + 1
    vmovsd xmm9, [rip+.Lc_split]
    vmulsd xmm10, xmm2, xmm9
    vsubsd xmm11, xmm10, xmm2
    vsubsd xmm10, xmm10, xmm11     # a_hi (26 bits)
    vsubsd xmm11, xmm2, xmm10      # a_lo

    vmovsd xmm12, [rip+.Lc_invln2_hi] # exact 26-bit hi
    vmovsd xmm13, [rip+.Lc_invln2_lo]
    vmulsd xmm4, xmm10, xmm12      # p1 = a_hi * b_hi (exact!)
    vmulsd xmm5, xmm11, xmm12      # a_lo * b_hi
    vmulsd xmm6, xmm2, xmm13       # ln_hi * b_lo
    vmulsd xmm7, xmm3, xmm12       # ln_lo * b_hi
    vaddsd xmm5, xmm5, xmm6
    vaddsd xmm5, xmm5, xmm7        # log2m_lo
    # TwoSum(p1, log2m_lo) -> (lm_hi=xmm4, lm_lo=xmm5)
    vaddsd xmm6, xmm4, xmm5
    vsubsd xmm7, xmm6, xmm4
    vsubsd xmm5, xmm5, xmm7
    vmovapd xmm4, xmm6

    # L = TwoSum((double)e, lm_hi) + lm_lo -> (L_hi=xmm2, L_lo=xmm3)
    vcvtsi2sd xmm6, xmm6, r8d
    vaddsd xmm2, xmm6, xmm4        # s = e + lm_hi
    vsubsd xmm7, xmm2, xmm6        # v = s - e
    vsubsd xmm8, xmm2, xmm7        # s - v
    vsubsd xmm6, xmm6, xmm8        # e - (s - v)
    vsubsd xmm4, xmm4, xmm7        # lm_hi - v
    vaddsd xmm3, xmm6, xmm4
    vaddsd xmm3, xmm3, xmm5        # L_lo
    # Re-normalize (L_hi, L_lo)
    vaddsd xmm6, xmm2, xmm3
    vsubsd xmm7, xmm6, xmm2
    vsubsd xmm3, xmm3, xmm7
    vmovapd xmm2, xmm6

    # Double-double multiply: y (xmm1) * (L_hi=xmm2, L_lo=xmm3) -> (P_hi=xmm4, P_lo=xmm5)
    vmulsd xmm10, xmm1, xmm9
    vsubsd xmm11, xmm10, xmm1
    vsubsd xmm10, xmm10, xmm11     # y_hi
    vsubsd xmm11, xmm1, xmm10      # y_lo

    vmulsd xmm12, xmm2, xmm9
    vsubsd xmm13, xmm12, xmm2
    vsubsd xmm12, xmm12, xmm13     # L_hi_hi
    vsubsd xmm13, xmm2, xmm12      # L_hi_lo

    vmulsd xmm4, xmm1, xmm2        # P_hi = y * L_hi
    vmulsd xmm6, xmm10, xmm12      # y_hi * L_hi_hi
    vsubsd xmm6, xmm6, xmm4
    vmulsd xmm7, xmm10, xmm13      # y_hi * L_hi_lo
    vaddsd xmm6, xmm6, xmm7
    vmulsd xmm7, xmm11, xmm12      # y_lo * L_hi_hi
    vaddsd xmm6, xmm6, xmm7
    vmulsd xmm7, xmm11, xmm13      # y_lo * L_hi_lo
    vaddsd xmm6, xmm6, xmm7        # exact error of y * L_hi
    vmulsd xmm7, xmm1, xmm3        # y * L_lo
    vaddsd xmm5, xmm6, xmm7        # P_lo

    # Range check P_hi + P_lo
    vucomisd xmm4, [rip+.Lc_ovf_lim]
    ja .Lpow_g_inf
    vucomisd xmm4, [rip+.Lc_udf_lim]
    jb .Lpow_g_zero

    # Split P_hi = k + f_hi, |f| <= 0.5
    vroundsd xmm6, xmm4, xmm4, 8   # k = round_nearest_even(P_hi)
    vcvtsd2si eax, xmm6            # k in eax
    vsubsd xmm7, xmm4, xmm6        # f_hi = P_hi - k
    vaddsd xmm7, xmm7, xmm5        # f = f_hi + P_lo
    vmulsd xmm2, xmm7, [rip+.Lc_ln2] # u = f * ln(2), |u| <= 0.3466

    # exp(u) = 1 + u * (1 + u * (1/2! + ... + u / 13!))
    vmovsd xmm3, [rip+.Lc_f13]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_f12]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_f11]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_f10]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_f9]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_f8]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_f7]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_f6]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_f5]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_f4]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_f3]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_half]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm3, xmm3, [rip+.Lc_one]
    vmulsd xmm3, xmm3, xmm2
    vaddsd xmm0, xmm3, [rip+.Lc_one]

    call .Lscalbn_f64
    vmovq rax, xmm0
    or rax, rdi
    vmovq xmm0, rax
    ret

.Lpow_g_inf:
    movabs rax, 0x7ff0000000000000
    or rax, rdi
    vmovq xmm0, rax
    ret
.Lpow_g_zero:
    vmovq xmm0, rdi
    ret

.Lpow_ret_one:
    vmovsd xmm0, [rip+.Lc_one]
    ret
.Lpow_ret_nan:
    movabs rax, 0x7ff8000000000000
    vmovq xmm0, rax
    ret
.Lpow_ret_x:
    ret
.Lpow_sqrt:
    test rax, rax
    js .Lpow_ret_nan
    vsqrtsd xmm0, xmm0, xmm0
    ret
.Lpow_rsqrt:
    test rax, rax
    js .Lpow_ret_nan
    vsqrtsd xmm2, xmm0, xmm0
    vmovsd xmm0, [rip+.Lc_one]
    vdivsd xmm0, xmm0, xmm2
    ret

.Lpow_x_zero:
    # rax = x (+-0.0), rdx = y, r11 = |y|
    # Check isOddInteger(y): |y| < 2^53 && trunc(y) == y && ((i64)y & 1) == 1
    xor ecx, ecx
    movabs r9, 0x4340000000000000
    cmp r11, r9
    jae .Lpow_xz_parity_done
    vroundsd xmm2, xmm1, xmm1, 11
    vucomisd xmm2, xmm1
    jne .Lpow_xz_parity_done
    vcvttsd2si r9, xmm1
    and r9d, 1
    mov ecx, r9d
.Lpow_xz_parity_done:
    test rdx, rdx
    js .Lpow_xz_neg_y
    # y > 0: odd -> x, else +0.0
    test ecx, ecx
    jnz .Lpow_ret_x
    vxorpd xmm0, xmm0, xmm0
    ret
.Lpow_xz_neg_y:
    # y < 0: odd -> copysign(+inf, x), else +inf
    movabs r9, 0x7ff0000000000000
    test ecx, ecx
    jz .Lpow_xz_pos_inf
    or r9, rax
.Lpow_xz_pos_inf:
    vmovq xmm0, r9
    ret

.Lpow_y_inf:
    # |y| == +inf; check x == -1.0 -> +1.0
    movabs rcx, 0xbff0000000000000
    cmp rax, rcx
    je .Lpow_ret_one
    movabs rcx, 0x3ff0000000000000
    cmp r10, rcx                   # |x| vs 1.0
    ja .Lpow_yi_gt1
    # |x| < 1.0: y > 0 -> +0.0, y < 0 -> +inf
    test rdx, rdx
    js .Lpow_ret_pos_inf
    vxorpd xmm0, xmm0, xmm0
    ret
.Lpow_yi_gt1:
    # |x| > 1.0: y > 0 -> +inf, y < 0 -> +0.0
    test rdx, rdx
    js .Lpow_ret_pos_zero
.Lpow_ret_pos_inf:
    movabs rax, 0x7ff0000000000000
    vmovq xmm0, rax
    ret
.Lpow_ret_pos_zero:
    vxorpd xmm0, xmm0, xmm0
    ret

.Lpow_x_inf:
    test rax, rax
    js .Lpow_x_ninf
    # +inf: y > 0 -> +inf, y < 0 -> +0.0
    test rdx, rdx
    js .Lpow_ret_pos_zero
    jmp .Lpow_ret_pos_inf
.Lpow_x_ninf:
    # pow(-inf, y) = pow(-0.0, -y)
    movabs rax, 0x8000000000000000
    vmovq xmm0, rax
    xor rdx, rax
    vmovq xmm1, rdx
    jmp .Lpow_x_zero

# -----------------------------------------------------------------------------
# .Lscalbn_f64(xmm0=x, eax=n) -> xmm0 = x * 2^n (handles subnormals, ovf, udf)
# Clobbers: eax, ecx, xmm2
# -----------------------------------------------------------------------------
.Lscalbn_f64:
    cmp eax, 1023
    jle .Lsc_chk_lo
    vmulsd xmm0, xmm0, [rip+.Lc_2p1023]
    sub eax, 1023
    cmp eax, 1023
    jle .Lsc_chk_lo
    vmulsd xmm0, xmm0, [rip+.Lc_2p1023]
    sub eax, 1023
    cmp eax, 1023
    jle .Lsc_chk_lo
    mov eax, 1023
    jmp .Lsc_apply
.Lsc_chk_lo:
    cmp eax, -1022
    jge .Lsc_apply
    vmulsd xmm0, xmm0, [rip+.Lc_2m1022]
    add eax, 1022
    cmp eax, -1022
    jge .Lsc_apply
    vmulsd xmm0, xmm0, [rip+.Lc_2m1022]
    add eax, 1022
    cmp eax, -1022
    jge .Lsc_apply
    mov eax, -1022
.Lsc_apply:
    add eax, 1023
    movsx rcx, eax
    shl rcx, 52
    vmovq xmm2, rcx
    vmulsd xmm0, xmm0, xmm2
    ret

# =============================================================================
# 1. Seam A: uint32_t up_record_store(const UpRecordIn *in, UpRecordOut *out)
#    Record layout: 144 bytes:
#      +0: u16 mask (rest of 16 bytes zero)
#      +16: i64 ival[8]
#      +80: f64 fval[8]
# =============================================================================
up_record_store:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 20008                 # 18432 (128 recs) + 1024 (64 cells) + locals
    # Stack frame:
    #   [rsp+0..1023]:     cells[64] (16 B each: +0 ci, +8 cf)
    #   [rsp+1024..19455]: inline store (128 * 144 = 18432 B)
    #   [rsp+19456]:       in ptr
    #   [rsp+19464]:       out ptr
    #   [rsp+19472]:       store ptr
    #   [rsp+19480]:       mmap_ptr (0 if stack)
    #   [rsp+19488]:       mmap_len
    #   [rsp+19496]:       rounds_left (u32), live_recs (u32)
    #   [rsp+19504]:       count (u32), max_recs (u32)
    #   [rsp+19512]:       ncells (u32), pad (u32)
    #   [rsp+19520]:       ops ptr

    test rdi, rdi
    jz .Lrec_bad_early
    test rsi, rsi
    jz .Lrec_bad_early
    mov eax, [rdi+8]               # count
    cmp eax, 262144
    ja .Lrec_bad_early
    mov ecx, [rdi+12]              # max_recs
    test ecx, ecx
    jz .Lrec_bad_early
    cmp ecx, 65536
    ja .Lrec_bad_early
    mov edx, [rdi+16]              # cells
    test edx, edx
    jz .Lrec_bad_early
    cmp edx, 64
    ja .Lrec_bad_early
    mov r8d, [rdi+20]              # rounds
    test r8d, r8d
    jz .Lrec_bad_early
    cmp r8d, 16
    ja .Lrec_bad_early
    mov r9, rax
    imul r9, r8
    cmp r9, 524288
    ja .Lrec_bad_early
    mov r10, [rdi]                 # ops
    test eax, eax
    jz .Lrec_args_ok
    test r10, r10
    jz .Lrec_bad_early
.Lrec_args_ok:
    mov [rsp+19456], rdi
    mov [rsp+19464], rsi
    mov [rsp+19504], eax           # count
    mov [rsp+19508], ecx           # max_recs
    mov [rsp+19512], edx           # ncells
    mov [rsp+19496], r8d           # rounds_left
    mov dword ptr [rsp+19500], 0   # live_recs
    mov [rsp+19520], r10           # ops
    mov qword ptr [rsp+19480], 0   # mmap_ptr
    mov qword ptr [rsp+19488], 0

    # Zero *out (40 bytes)
    xor eax, eax
    mov [rsi], rax
    mov [rsi+8], rax
    mov [rsi+16], rax
    mov [rsi+24], rax
    mov [rsi+32], rax

    # Choose stack vs mmap store
    cmp ecx, 128
    ja .Lrec_need_mmap
    lea rax, [rsp+1024]
    mov [rsp+19472], rax
    jmp .Lrec_round_loop
.Lrec_need_mmap:
    imul rdi, rcx, 144
    add rdi, 4095
    and rdi, -4096
    mov [rsp+19488], rdi
    call .Lmmap_anon
    test rax, rax
    jz .Lrec_oom
    mov [rsp+19480], rax
    mov [rsp+19472], rax

.Lrec_round_loop:
    # Zero cells[0..ncells-1]
    mov ecx, [rsp+19512]
    shl ecx, 1                     # qwords
    mov rdi, rsp
    xor eax, eax
    rep stosq

    xor r12d, r12d                 # live_recs = 0
    xor r13d, r13d                 # op index i = 0
    mov r14, [rsp+19520]           # ops ptr
    mov r15, [rsp+19464]           # out ptr
    mov rbx, [rsp+19472]           # store base

.Lrec_op_loop:
    cmp r13d, [rsp+19504]
    jae .Lrec_round_end
    mov eax, [r14]                 # kind
    cmp eax, 4
    ja .Lrec_mid_bad
    je .Lrec_do_apply
    cmp eax, 1
    jb .Lrec_do_create
    je .Lrec_do_set_i64
    cmp eax, 2
    je .Lrec_do_set_f64

    # kind == 3: UP_REC_CLEAR
    mov ecx, [r14+4]               # id
    cmp ecx, r12d
    jae .Lrec_mid_bad
    mov edx, [r14+8]               # field
    cmp edx, 15
    ja .Lrec_mid_bad
    imul rcx, rcx, 144
    movzx eax, word ptr [rbx+rcx]
    btr eax, edx
    mov [rbx+rcx], ax
    jmp .Lrec_op_next

.Lrec_do_create:
    cmp r12d, [rsp+19508]
    jae .Lrec_mid_bad
    mov edx, [r14+8]               # init_mask
    cmp edx, 0xffff
    ja .Lrec_mid_bad
    imul rbp, r12, 144
    add rbp, rbx                   # rec ptr
    mov [rbp], dx
    mov r8, [r14+16]               # base_i
    xor ecx, ecx
.Lrec_cr_i:
    bt edx, ecx
    jnc .Lrec_cr_i_next
    imul rax, rcx, 17
    add rax, r8
    mov [rbp+16+rcx*8], rax
.Lrec_cr_i_next:
    inc ecx
    cmp ecx, 8
    jb .Lrec_cr_i

    vmovsd xmm0, [r14+24]          # base_f
    vmovsd xmm2, [rip+.Lc_qtr]     # 0.25
    xor ecx, ecx
.Lrec_cr_f:
    lea eax, [ecx+8]
    bt edx, eax
    jnc .Lrec_cr_f_next
    vcvtsi2sd xmm1, xmm1, ecx
    vmulsd xmm1, xmm1, xmm2
    vaddsd xmm1, xmm0, xmm1
    vmovsd [rbp+80+rcx*8], xmm1
.Lrec_cr_f_next:
    inc ecx
    cmp ecx, 8
    jb .Lrec_cr_f
    inc r12d
    jmp .Lrec_op_next

.Lrec_do_set_i64:
    mov ecx, [r14+4]
    cmp ecx, r12d
    jae .Lrec_mid_bad
    mov edx, [r14+8]
    cmp edx, 7
    ja .Lrec_mid_bad
    imul rcx, rcx, 144
    add rcx, rbx
    mov rax, [r14+16]
    mov [rcx+16+rdx*8], rax
    movzx eax, word ptr [rcx]
    bts eax, edx
    mov [rcx], ax
    jmp .Lrec_op_next

.Lrec_do_set_f64:
    mov ecx, [r14+4]
    cmp ecx, r12d
    jae .Lrec_mid_bad
    mov edx, [r14+8]
    cmp edx, 8
    jb .Lrec_mid_bad
    cmp edx, 15
    ja .Lrec_mid_bad
    imul rcx, rcx, 144
    add rcx, rbx
    mov rax, [r14+24]
    lea r8d, [edx-8]
    mov [rcx+80+r8*8], rax
    movzx eax, word ptr [rcx]
    bts eax, edx
    mov [rcx], ax
    jmp .Lrec_op_next

.Lrec_do_apply:
    mov ecx, [r14+4]               # id
    mov edx, [r14+12]              # aux
    mov r8d, edx
    and r8d, 0xffff                # aux_rec
    mov r9d, edx
    shr r9d, 16
    and r9d, 63                    # cidx
    shr edx, 22
    jnz .Lrec_mid_bad
    cmp ecx, r12d
    jae .Lrec_mid_bad
    cmp r8d, r12d
    jae .Lrec_mid_bad
    cmp r9d, [rsp+19512]
    jae .Lrec_mid_bad
    mov eax, [r14+8]               # handler
    cmp eax, 4
    jae .Lrec_bad_handler
    cmp ecx, r8d
    jne .Lrec_no_alias
    inc qword ptr [r15+16]         # alias_hits++
.Lrec_no_alias:
    imul rcx, rcx, 144
    add rcx, rbx                   # rec
    imul r8, r8, 144
    add r8, rbx                    # aux_r
    shl r9d, 4
    lea r9, [rsp+r9]               # cell ptr
    cmp eax, 1
    jb .Lrec_h0
    je .Lrec_h1
    cmp eax, 2
    je .Lrec_h2

    # handler 3: fold all 16 fields + cell
    movzx r10d, word ptr [rcx]
    xor ebp, ebp                   # k = 0..15
.Lrec_h3_loop:
    bt r10d, ebp
    jnc .Lrec_h3_abs
    cmp ebp, 8
    jae .Lrec_h3_f
    mov rsi, [rcx+16+rbp*8]
    jmp .Lrec_h3_mix
.Lrec_h3_f:
    mov rsi, [rcx+16+rbp*8]        # note: +80+(k-8)*8 == +16+k*8!
.Lrec_h3_mix:
    mov rax, rbp
    shl rax, 56
    xor rsi, rax
    mov rdi, [r15]
    call .Lmix64
    mov [r15], rax
    jmp .Lrec_h3_next
.Lrec_h3_abs:
    inc qword ptr [r15+8]
    mov esi, 0xa5a50000
    or esi, ebp
    mov rdi, [r15]
    call .Lmix64
    mov [r15], rax
.Lrec_h3_next:
    inc ebp
    cmp ebp, 16
    jb .Lrec_h3_loop
    mov rdi, [r15+24]
    mov rsi, [r9]
    call .Lmix64
    mov rdi, rax
    mov rsi, [r9+8]
    call .Lmix64
    mov [r15+24], rax
    jmp .Lrec_op_next

.Lrec_h0:
    movzx r10d, word ptr [rcx]
    xor eax, eax
    bt r10d, 0
    jc .Lrec_h0_f0
    inc qword ptr [r15+8]
    jmp .Lrec_h0_chk7
.Lrec_h0_f0:
    mov rax, [rcx+16]
.Lrec_h0_chk7:
    xor edx, edx
    bt r10d, 7
    jc .Lrec_h0_f7
    inc qword ptr [r15+8]
    jmp .Lrec_h0_done
.Lrec_h0_f7:
    mov rdx, [rcx+72]
.Lrec_h0_done:
    add rax, rdx
    add rax, [r9]
    mov [r9], rax
    mov [r8+24], rax               # aux_r.ival[1]
    or word ptr [r8], 2
    jmp .Lrec_op_next

.Lrec_h1:
    movzx r10d, word ptr [rcx]
    vxorpd xmm0, xmm0, xmm0
    bt r10d, 8
    jc .Lrec_h1_f8
    inc qword ptr [r15+8]
    jmp .Lrec_h1_chk15
.Lrec_h1_f8:
    vmovsd xmm0, [rcx+80]
.Lrec_h1_chk15:
    vxorpd xmm1, xmm1, xmm1
    bt r10d, 15
    jc .Lrec_h1_f15
    inc qword ptr [r15+8]
    jmp .Lrec_h1_done
.Lrec_h1_f15:
    vmovsd xmm1, [rcx+136]
.Lrec_h1_done:
    vmulsd xmm0, xmm0, [rip+.Lc_1p25]
    vaddsd xmm0, xmm0, xmm1
    vaddsd xmm0, xmm0, [r9+8]
    vmovsd [r9+8], xmm0
    vmovsd [r8+88], xmm0           # aux_r.fval[1]
    or word ptr [r8], 512
    jmp .Lrec_op_next

.Lrec_h2:
    movzx r10d, word ptr [rcx]
    xor eax, eax
    bt r10d, 3
    jc .Lrec_h2_a
    inc qword ptr [r15+8]
    jmp .Lrec_h2_chkb
.Lrec_h2_a:
    mov rax, [rcx+40]              # rec.ival[3]
.Lrec_h2_chkb:
    movzx r11d, word ptr [r8]
    xor edx, edx
    bt r11d, 1
    jc .Lrec_h2_b
    inc qword ptr [r15+8]
    jmp .Lrec_h2_done
.Lrec_h2_b:
    mov rdx, [r8+24]               # aux_r.ival[1]
.Lrec_h2_done:
    lea rax, [rax+rax*2]
    add rax, rdx
    add rax, [r9]
    xor [r9], rax
    mov [rcx+48], rax              # rec.ival[4]
    or word ptr [rcx], 16
    jmp .Lrec_op_next

.Lrec_op_next:
    add r14, 32
    inc r13d
    jmp .Lrec_op_loop

.Lrec_round_end:
    mov rdi, [r15+24]
    mov esi, r12d
    call .Lmix64
    mov [r15+24], rax
    xor ebp, ebp
.Lrec_fold_cells:
    cmp ebp, [rsp+19512]
    jae .Lrec_round_next
    mov ecx, ebp
    shl ecx, 4
    mov rdi, [r15+24]
    mov rsi, [rsp+rcx]
    call .Lmix64
    mov rdi, rax
    mov ecx, ebp
    shl ecx, 4
    mov rsi, [rsp+rcx+8]
    call .Lmix64
    mov [r15+24], rax
    inc ebp
    jmp .Lrec_fold_cells

.Lrec_round_next:
    dec dword ptr [rsp+19496]
    jnz .Lrec_round_loop

    mov [r15+32], r12d
    mov eax, [rsp+19504]
    mov [r15+36], eax
    xor ebx, ebx                   # UP_OK
    jmp .Lrec_cleanup

.Lrec_mid_bad:
    mov [r15+32], r12d
    mov [r15+36], r13d
    mov ebx, 1                     # UP_BAD_ARGS
    jmp .Lrec_cleanup
.Lrec_bad_handler:
    mov [r15+32], r12d
    mov [r15+36], r13d
    mov ebx, 7                     # UP_BAD_HANDLER
    jmp .Lrec_cleanup
.Lrec_oom:
    mov ebx, 2                     # UP_OOM
.Lrec_cleanup:
    mov rdi, [rsp+19480]
    mov rsi, [rsp+19488]
    call .Lmunmap_anon
    mov eax, ebx
    jmp .Lrec_epilog
.Lrec_bad_early:
    mov eax, 1
.Lrec_epilog:
    add rsp, 20008
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# =============================================================================
# Shared Dynamic Table Core (used by up_table_sparse & up_composed_session)
# Table header (32 bytes):
#   +0:  slots ptr (each slot = 32 B: +0 key_bits, +8 val_bits, +16 key_tag(u8),
#                   +17 val_tag(u8), +18 state(u8: 0=empty,1=live,2=tomb))
#   +8:  cap (u32, power of 2), count (u32, live)
#   +16: used (u32, live + tombs), is_mmap (u32)
#   +24: mmap_len (u64)
# =============================================================================

# .Ltbl_norm_key(rdi=bits, rsi=tag) -> rax=bits, rdx=tag (normalized)
# Also checks NaN: returns rdx=2, rax=0x7ff8000000000000 for NaN
.Ltbl_norm_key:
    mov rax, rdi
    mov rdx, rsi
    cmp rdx, 2                     # UP_F64
    jne .Ltnk_ret
    movabs rcx, 0x7fffffffffffffff
    mov r8, rax
    and r8, rcx
    movabs r9, 0x7ff0000000000000
    cmp r8, r9
    ja .Ltnk_nan
    je .Ltnk_ret                   # +-inf stays f64
    test r8, r8
    jz .Ltnk_zero                  # +-0.0 -> int 0
    vmovq xmm0, rax
    vroundsd xmm1, xmm0, xmm0, 11  # trunc(x)
    vucomisd xmm1, xmm0
    jne .Ltnk_ret
    vucomisd xmm0, [rip+.Lc_n2p63]
    jb .Ltnk_ret
    vucomisd xmm0, [rip+.Lc_2p63]
    jae .Ltnk_ret
    vcvttsd2si rax, xmm0
    mov edx, 1
    ret
.Ltnk_zero:
    xor eax, eax
    mov edx, 1
    ret
.Ltnk_nan:
    movabs rax, 0x7ff8000000000000
    mov edx, 2
.Ltnk_ret:
    ret

# .Ltbl_hash(rdi=bits, esi=tag) -> rax=hash
.Ltbl_hash:
    mov rax, rdi
    movzx rcx, sil
    shl rcx, 56
    xor rax, rcx
    mov rcx, rax
    shr rcx, 33
    xor rax, rcx
    movabs rcx, 0xff51afd7ed558ccd
    imul rax, rcx
    mov rcx, rax
    shr rcx, 33
    xor rax, rcx
    ret

# .Ltbl_get(rdi=Table*, rsi=kbits, edx=ktag) -> rax=vbits, rdx=vtag (0,0 if absent)
.Ltbl_get:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov rdi, rsi
    mov esi, edx
    call .Ltbl_hash
    mov r8, [rbx]                  # slots
    mov r9d, [rbx+8]               # cap
    lea r10d, [r9d-1]              # mask
    and eax, r10d                  # idx
.Ltg_loop:
    mov rcx, rax
    shl rcx, 5
    add rcx, r8
    movzx edx, byte ptr [rcx+18]
    test edx, edx
    jz .Ltg_miss
    cmp edx, 1
    jne .Ltg_next
    cmp [rcx], r12
    jne .Ltg_next
    cmp byte ptr [rcx+16], r13b
    jne .Ltg_next
    mov rax, [rcx+8]
    movzx edx, byte ptr [rcx+17]
    pop r13
    pop r12
    pop rbx
    ret
.Ltg_next:
    inc eax
    and eax, r10d
    jmp .Ltg_loop
.Ltg_miss:
    xor eax, eax
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    ret

# .Ltbl_rehash(rdi=Table*, esi=new_cap) -> eax=0 (OK) or 2 (OOM)
.Ltbl_rehash:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                   # Table*
    mov r12d, esi                  # new_cap
    mov r13, r12
    shl r13, 5                     # new_bytes
    add r13, 4095
    and r13, -4096                 # aligned mmap_len
    mov rdi, r13
    call .Lmmap_anon
    test rax, rax
    jz .Ltr_oom
    mov r14, rax                   # new_slots
    mov r15, [rbx]                 # old_slots
    mov ebp, [rbx+8]               # old_cap
    lea r11d, [r12d-1]             # new_mask
    xor ecx, ecx
.Ltr_copy:
    cmp ecx, ebp
    jae .Ltr_done
    mov r8, rcx
    shl r8, 5
    add r8, r15
    cmp byte ptr [r8+18], 1
    jne .Ltr_next
    push rcx
    push r8
    push r11
    mov rdi, [r8]
    movzx esi, byte ptr [r8+16]
    call .Ltbl_hash
    pop r11
    pop r8
    pop rcx
    and eax, r11d
.Ltr_ins:
    mov r9, rax
    shl r9, 5
    add r9, r14
    cmp byte ptr [r9+18], 0
    je .Ltr_put
    inc eax
    and eax, r11d
    jmp .Ltr_ins
.Ltr_put:
    mov r10, [r8]
    mov [r9], r10
    mov r10, [r8+8]
    mov [r9+8], r10
    movzx eax, word ptr [r8+16]
    mov [r9+16], ax
    mov byte ptr [r9+18], 1
.Ltr_next:
    inc ecx
    jmp .Ltr_copy
.Ltr_done:
    cmp dword ptr [rbx+20], 0
    je .Ltr_no_free
    mov rdi, r15
    mov rsi, [rbx+24]
    call .Lmunmap_anon
.Ltr_no_free:
    mov [rbx], r14
    mov [rbx+8], r12d
    mov eax, [rbx+12]
    mov [rbx+16], eax              # used = count (tombs cleared)
    mov dword ptr [rbx+20], 1
    mov [rbx+24], r13
    xor eax, eax
    jmp .Ltr_ret
.Ltr_oom:
    mov eax, 2
.Ltr_ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# .Ltbl_set(rdi=Table*, rsi=kbits, edx=ktag, rcx=vbits, r8d=vtag) -> eax=0 or 2(OOM)
.Ltbl_set:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi                   # kbits
    mov r13d, edx                  # ktag
    mov r14, rcx                   # vbits
    mov r15d, r8d                  # vtag

    # If deleting (vtag == 0), find and tomb
    test r15d, r15d
    jz .Lts_delete

    # Check load factor: (used + 1) * 4 > cap * 3
    mov eax, [rbx+16]
    inc eax
    shl eax, 2
    mov ecx, [rbx+8]
    lea edx, [ecx+ecx*2]
    cmp eax, edx
    jbe .Lts_probe
    # If count * 4 <= cap and cap <= 64 and !is_mmap, compact in place via stack?
    # Compact (same cap, or in-place on stack if !is_mmap) whenever live count * 2 <= cap
    mov eax, [rbx+12]
    shl eax, 1
    cmp eax, ecx
    ja .Lts_grow
    cmp dword ptr [rbx+20], 0
    jne .Lts_same_cap
    # In-place stack compaction for small stack-backed table (cap <= 64)!
    sub rsp, 2048
    mov rdi, rsp
    mov rdx, [rbx]
    mov r8d, ecx
    shl r8d, 2                     # qwords = cap * 4
    mov rsi, rdx
    mov ecx, r8d
    rep movsq
    # Zero original table
    mov rdi, [rbx]
    xor eax, eax
    mov ecx, r8d
    rep stosq
    # Reinsert live slots from rsp
    mov rbp, [rbx]
    mov r8d, [rbx+8]
    lea r9d, [r8d-1]
    xor ecx, ecx
.Lts_comp_loop:
    cmp ecx, r8d
    jae .Lts_comp_done
    mov r10, rcx
    shl r10, 5
    add r10, rsp
    cmp byte ptr [r10+18], 1
    jne .Lts_comp_next
    push rcx
    push r8
    push r9
    push r10
    mov rdi, [r10]
    movzx esi, byte ptr [r10+16]
    call .Ltbl_hash
    pop r10
    pop r9
    pop r8
    pop rcx
    and eax, r9d
.Lts_comp_ins:
    mov r11, rax
    shl r11, 5
    add r11, rbp
    cmp byte ptr [r11+18], 0
    je .Lts_comp_put
    inc eax
    and eax, r9d
    jmp .Lts_comp_ins
.Lts_comp_put:
    mov rdx, [r10]
    mov [r11], rdx
    mov rdx, [r10+8]
    mov [r11+8], rdx
    movzx edx, word ptr [r10+16]
    mov [r11+16], dx
    mov byte ptr [r11+18], 1
.Lts_comp_next:
    inc ecx
    jmp .Lts_comp_loop
.Lts_comp_done:
    add rsp, 2048
    mov eax, [rbx+12]
    mov [rbx+16], eax
    jmp .Lts_probe

.Lts_same_cap:
    mov rdi, rbx
    mov esi, ecx
    call .Ltbl_rehash
    test eax, eax
    jnz .Lts_ret
    jmp .Lts_probe
.Lts_grow:
    mov rdi, rbx
    lea esi, [ecx+ecx]
    call .Ltbl_rehash
    test eax, eax
    jnz .Lts_ret

.Lts_probe:
    mov rdi, r12
    mov esi, r13d
    call .Ltbl_hash
    mov r8, [rbx]
    mov r9d, [rbx+8]
    lea r10d, [r9d-1]
    and eax, r10d
    xor rbp, rbp                   # first tombstone ptr = 0
.Lts_loop:
    mov rcx, rax
    shl rcx, 5
    add rcx, r8
    movzx edx, byte ptr [rcx+18]
    test edx, edx
    jz .Lts_empty
    cmp edx, 2
    je .Lts_tomb
    cmp [rcx], r12
    jne .Lts_next
    cmp byte ptr [rcx+16], r13b
    jne .Lts_next
    # Update existing
    mov [rcx+8], r14
    mov [rcx+17], r15b
    xor eax, eax
    jmp .Lts_ret
.Lts_tomb:
    test rbp, rbp
    jnz .Lts_next
    mov rbp, rcx
.Lts_next:
    inc eax
    and eax, r10d
    jmp .Lts_loop
.Lts_empty:
    test rbp, rbp
    jz .Lts_use_empty
    mov rcx, rbp
    jmp .Lts_store_new
.Lts_use_empty:
    inc dword ptr [rbx+16]         # used++
.Lts_store_new:
    mov [rcx], r12
    mov [rcx+8], r14
    mov [rcx+16], r13b
    mov [rcx+17], r15b
    mov byte ptr [rcx+18], 1
    inc dword ptr [rbx+12]         # count++
    xor eax, eax
    jmp .Lts_ret

.Lts_delete:
    mov rdi, r12
    mov esi, r13d
    call .Ltbl_hash
    mov r8, [rbx]
    mov r9d, [rbx+8]
    lea r10d, [r9d-1]
    and eax, r10d
.Lts_del_loop:
    mov rcx, rax
    shl rcx, 5
    add rcx, r8
    movzx edx, byte ptr [rcx+18]
    test edx, edx
    jz .Lts_del_done
    cmp edx, 1
    jne .Lts_del_next
    cmp [rcx], r12
    jne .Lts_del_next
    cmp byte ptr [rcx+16], r13b
    jne .Lts_del_next
    mov byte ptr [rcx+18], 2       # tombstone
    dec dword ptr [rbx+12]
    jmp .Lts_del_done
.Lts_del_next:
    inc eax
    and eax, r10d
    jmp .Lts_del_loop
.Lts_del_done:
    xor eax, eax
.Lts_ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# .Ltbl_border(rdi=Table*) -> rax=border (i64)
.Ltbl_border:
    push rbp
    push rbx
    push r12
    push r13
    sub rsp, 264                   # counts[64] (256 B) + alignment
    mov rbx, rdi
    # Zero counts[64]
    mov rdi, rsp
    xor eax, eax
    mov ecx, 32
    rep stosq

    mov r8, [rbx]                  # slots
    mov r9d, [rbx+8]               # cap
    xor ecx, ecx
.Ltb_scan:
    cmp ecx, r9d
    jae .Ltb_find_p
    mov rdx, rcx
    shl rdx, 5
    add rdx, r8
    cmp byte ptr [rdx+18], 1
    jne .Ltb_scan_next
    cmp byte ptr [rdx+16], 1       # UP_I64
    jne .Ltb_scan_next
    mov rax, [rdx]
    cmp rax, 1
    jl .Ltb_scan_next
    lzcnt r10, rax
    mov eax, 64
    sub eax, r10d                  # bit in 1..63
    inc dword ptr [rsp+rax*4]
.Ltb_scan_next:
    inc ecx
    jmp .Ltb_scan

.Ltb_find_p:
    xor r12, r12                   # cum = 0
    xor r13, r13                   # best_p = 0
    mov ecx, 1
.Ltb_p_loop:
    mov eax, [rsp+rcx*4]
    add r12, rax
    cmp ecx, 3
    jb .Ltb_p_next
    mov rdx, 1
    shl rdx, cl                    # p = 1 << m
    mov r8, rdx
    shr r8, 1                      # p / 2
    cmp r12, r8
    jbe .Ltb_p_next
    mov r13, rdx
.Ltb_p_next:
    inc ecx
    cmp ecx, 63
    jb .Ltb_p_loop

    test r13, r13
    jz .Ltb_unbound
    lea r12, [r13-1]               # hi_init = best_p - 1
    mov rdi, rbx
    mov rsi, r12
    mov edx, 1
    call .Ltbl_get
    test edx, edx
    jnz .Ltb_unbound_from_p
    # Binary search [lo=0, hi=best_p-1]
    xor rbp, rbp                   # lo = 0
.Ltb_bs1:
    mov rax, r12
    sub rax, rbp
    cmp rax, 1
    jle .Ltb_ret_lo
    shr rax, 1
    add rax, rbp                   # mid
    push rax
    mov rdi, rbx
    mov rsi, rax
    mov edx, 1
    call .Ltbl_get
    pop rax
    test edx, edx
    jz .Ltb_bs1_hi
    mov rbp, rax
    jmp .Ltb_bs1
.Ltb_bs1_hi:
    mov r12, rax
    jmp .Ltb_bs1

.Ltb_unbound:
    xor rbp, rbp                   # i = 0
    jmp .Ltb_ub_start
.Ltb_unbound_from_p:
    lea rbp, [r13-1]               # i = best_p - 1
.Ltb_ub_start:
    lea r12, [rbp+1]               # j = i + 1
.Ltb_ub_loop:
    mov rdi, rbx
    mov rsi, r12
    mov edx, 1
    call .Ltbl_get
    test edx, edx
    jz .Ltb_bs1
    mov rbp, r12
    movabs rax, 0x3fffffffffffffff
    cmp r12, rax
    jg .Ltb_lin
    add r12, r12
    jmp .Ltb_ub_loop
.Ltb_lin:
    inc rbp
    mov rdi, rbx
    mov rsi, rbp
    mov edx, 1
    call .Ltbl_get
    test edx, edx
    jnz .Ltb_lin
    dec rbp
.Ltb_ret_lo:
    mov rax, rbp
    add rsp, 264
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# =============================================================================
# 2. Seam B: uint32_t up_table_sparse(const UpTableIn *in)
# =============================================================================
up_table_sparse:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 17000                 # 512 B (16 headers) + 16384 B (8 inline 64-slot tables) + locals
    # [rsp+0..511]:     Table hdr[16] (32 B each)
    # [rsp+512..16895]: inline slots (8 * 2048 B = 16384 B; for tables<=8, 64 slots each; for tables>8, 32 slots each = 16 * 1024 B!)
    # [rsp+16896]:      ntables (u32), count (u32)

    test rdi, rdi
    jz .Lut_bad_early
    mov eax, [rdi+16]              # count
    mov ecx, [rdi+20]              # tables
    test ecx, ecx
    jz .Lut_bad_early
    cmp ecx, 16
    ja .Lut_bad_early
    cmp eax, 262144
    ja .Lut_bad_early
    mov r12, [rdi]                 # ops
    mov r13, [rdi+8]               # obs
    test eax, eax
    jz .Lut_ok_empty
    test r12, r12
    jz .Lut_bad_early
    test r13, r13
    jz .Lut_bad_early

    mov [rsp+16896], ecx           # ntables
    mov [rsp+16900], eax           # count
    # Zero headers + inline pool
    mov rdi, rsp
    xor eax, eax
    mov ecx, 2112                  # (512 + 16384) / 8
    rep stosq

    # Initialize inline slots per table: 64 slots if ntables<=8, else 32 slots
    mov ecx, [rsp+16896]
    mov edx, 64
    mov r8d, 2048
    cmp ecx, 8
    jbe .Lut_init_hdrs
    mov edx, 32
    mov r8d, 1024
.Lut_init_hdrs:
    lea r9, [rsp+512]
    xor eax, eax
.Lut_hdr_loop:
    mov r10, rax
    shl r10, 5
    mov [rsp+r10], r9
    mov [rsp+r10+8], edx
    add r9, r8
    inc eax
    cmp eax, ecx
    jb .Lut_hdr_loop

    xor r14d, r14d                 # op index i = 0
    mov r15d, [rsp+16900]          # count
.Lut_op_loop:
    cmp r14d, r15d
    jae .Lut_done_ok
    mov eax, [r12]                 # target
    cmp eax, [rsp+16896]
    jae .Lut_mid_bad
    mov ebx, [r12+4]               # action
    cmp ebx, 2
    ja .Lut_mid_bad
    shl eax, 5
    lea rbp, [rsp+rax]             # Table*

    cmp ebx, 2
    je .Lut_do_border

    # Validate key canonical
    mov rdi, [r12+8]               # key.bits
    mov rsi, [r12+16]              # key.tag
    cmp rsi, 4
    ja .Lut_mid_bad
    test rsi, rsi
    jnz .Lut_k_not_nil
    test rdi, rdi
    jnz .Lut_mid_bad
    jmp .Lut_k_valid
.Lut_k_not_nil:
    cmp rsi, 3
    jne .Lut_k_valid
    cmp rdi, 1
    ja .Lut_mid_bad
.Lut_k_valid:
    test ebx, ebx
    jz .Lut_do_read

    # Validate value canonical for WRITE
    mov rcx, [r12+24]
    mov r8, [r12+32]
    cmp r8, 4
    ja .Lut_mid_bad
    test r8, r8
    jnz .Lut_v_not_nil
    test rcx, rcx
    jnz .Lut_mid_bad
    jmp .Lut_v_valid
.Lut_v_not_nil:
    cmp r8, 3
    jne .Lut_v_valid
    cmp rcx, 1
    ja .Lut_mid_bad
.Lut_v_valid:
    call .Ltbl_norm_key            # rax=nbits, rdx=ntag
    test rdx, rdx
    jz .Lut_w_key_nil
    cmp rdx, 2
    jne .Lut_w_ok
    movabs r9, 0x7ff8000000000000
    cmp rax, r9
    je .Lut_w_key_nan
.Lut_w_ok:
    mov rdi, rbp
    mov rsi, rax
    # edx = ntag
    mov rcx, [r12+24]
    mov r8d, [r12+32]
    call .Ltbl_set
    test eax, eax
    jnz .Lut_mid_oom
    xor eax, eax
    mov [r13], rax
    mov [r13+8], rax
    mov [r13+16], rax
    jmp .Lut_op_next

.Lut_w_key_nil:
    xor eax, eax
    mov [r13], rax
    mov [r13+8], rax
    mov qword ptr [r13+16], 3      # UP_KEY_NIL
    jmp .Lut_op_next
.Lut_w_key_nan:
    xor eax, eax
    mov [r13], rax
    mov [r13+8], rax
    mov qword ptr [r13+16], 4      # UP_KEY_NAN
    jmp .Lut_op_next

.Lut_do_read:
    call .Ltbl_norm_key
    test rdx, rdx
    jz .Lut_r_nil
    cmp rdx, 2
    jne .Lut_r_lookup
    movabs r9, 0x7ff8000000000000
    cmp rax, r9
    je .Lut_r_nil
.Lut_r_lookup:
    mov rdi, rbp
    mov rsi, rax
    call .Ltbl_get
    mov [r13], rax
    mov [r13+8], rdx
    mov qword ptr [r13+16], 0
    jmp .Lut_op_next
.Lut_r_nil:
    xor eax, eax
    mov [r13], rax
    mov [r13+8], rax
    mov [r13+16], rax
    jmp .Lut_op_next

.Lut_do_border:
    mov rdi, rbp
    call .Ltbl_border
    mov [r13], rax
    mov qword ptr [r13+8], 1       # UP_I64
    mov qword ptr [r13+16], 0

.Lut_op_next:
    add r12, 40
    add r13, 24
    inc r14d
    jmp .Lut_op_loop

.Lut_done_ok:
    xor ebx, ebx
    jmp .Lut_cleanup
.Lut_mid_bad:
    mov ebx, 1
    jmp .Lut_cleanup
.Lut_mid_oom:
    mov ebx, 2
.Lut_cleanup:
    xor r14d, r14d
.Lut_free_loop:
    cmp r14d, [rsp+16896]
    jae .Lut_ret_ebx
    mov rax, r14
    shl rax, 5
    cmp dword ptr [rsp+rax+20], 0
    je .Lut_free_next
    mov rdi, [rsp+rax]
    mov rsi, [rsp+rax+24]
    call .Lmunmap_anon
.Lut_free_next:
    inc r14d
    jmp .Lut_free_loop
.Lut_ret_ebx:
    mov eax, ebx
    jmp .Lut_epilog
.Lut_ok_empty:
    xor eax, eax
    jmp .Lut_epilog
.Lut_bad_early:
    mov eax, 1
.Lut_epilog:
    add rsp, 17000
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# =============================================================================
# 3. Seam C: uint32_t up_array_stencil(const UpArrayIn *in, UpArrayOut *out)
#    Zero syscalls. Strict non-FMA, non-reassociated IEEE-754.
# =============================================================================
up_array_stencil:
    push rbx
    push r12
    push r13
    push r14
    push r15

    test rdi, rdi
    jz .Larr_bad
    test rsi, rsi
    jz .Larr_bad
    cmp dword ptr [rdi+36], 0      # pad == 0
    jne .Larr_bad
    mov r8d, [rdi+24]              # n
    cmp r8d, 262144
    ja .Larr_bad
    mov r9d, [rdi+28]              # passes
    test r9d, r9d
    jz .Larr_bad
    cmp r9d, 32
    ja .Larr_bad
    mov r10, r8
    imul r10, r9                   # work = passes * n
    cmp r10, 2097152
    ja .Larr_bad
    mov eax, [rdi+32]              # mode
    cmp eax, 2
    ja .Larr_bad
    mov r11, [rdi]                 # src
    mov r12, [rdi+8]               # aux
    mov r13, [rdi+16]              # dst
    test r8d, r8d
    jz .Larr_zero_n
    test r11, r11
    jz .Larr_bad
    test r12, r12
    jz .Larr_bad
    test r13, r13
    jz .Larr_bad

    vmovsd xmm0, [rdi+40]          # alpha
    vmovsd xmm1, [rdi+48]          # beta
    vmovsd xmm2, [rdi+56]          # gamma
    vmovsd xmm3, [rdi+64]          # lo
    vmovsd xmm4, [rdi+72]          # hi
    vxorpd xmm7, xmm7, xmm7        # ordered_acc = 0.0

    cmp eax, 1
    je .Larr_m1
    ja .Larr_m2

    # Mode 0: UP_ARR_STENCIL (ascending)
    # Vector-safe iff !(src < dst < src + n*8) && !(aux < dst < aux + n*8)
    lea rcx, [r8*8]
    mov rdx, r13
    sub rdx, r11
    cmp rdx, 0
    jle .Larr_m0_chk_aux
    cmp rdx, rcx
    jb .Larr_m0_scalar
.Larr_m0_chk_aux:
    mov rdx, r13
    sub rdx, r12
    cmp rdx, 0
    jle .Larr_m0_avx
    cmp rdx, rcx
    jb .Larr_m0_scalar

.Larr_m0_avx:
    vbroadcastsd ymm8, xmm0
    vbroadcastsd ymm9, xmm1
    vbroadcastsd ymm10, xmm2
    vbroadcastsd ymm11, xmm3
    vbroadcastsd ymm12, xmm4
    mov r14d, r9d
.Larr_m0_vp:
    xor ecx, ecx
    mov edx, r8d
    and edx, -4
.Larr_m0_vl:
    cmp ecx, edx
    jae .Larr_m0_vt
    vmovupd ymm5, [r11+rcx*8]
    vmulpd ymm5, ymm5, ymm8
    vaddpd ymm5, ymm5, [r12+rcx*8]
    vmulpd ymm5, ymm5, ymm9
    vaddpd ymm5, ymm5, ymm10
    vcmppd ymm6, ymm5, ymm11, 1    # v < lo
    vblendvpd ymm5, ymm5, ymm11, ymm6
    vcmppd ymm6, ymm12, ymm5, 1    # hi < v1
    vblendvpd ymm5, ymm5, ymm12, ymm6
    vmovupd [r13+rcx*8], ymm5
    add ecx, 4
    jmp .Larr_m0_vl
.Larr_m0_vt:
    cmp ecx, r8d
    jae .Larr_m0_vp_next
    vmovsd xmm5, [r11+rcx*8]
    vmulsd xmm5, xmm5, xmm0
    vaddsd xmm5, xmm5, [r12+rcx*8]
    vmulsd xmm5, xmm5, xmm1
    vaddsd xmm5, xmm5, xmm2
    vcmpsd xmm6, xmm5, xmm3, 1
    vblendvpd xmm5, xmm5, xmm3, xmm6
    vcmpsd xmm6, xmm4, xmm5, 1
    vblendvpd xmm5, xmm5, xmm4, xmm6
    vmovsd [r13+rcx*8], xmm5
    inc ecx
    jmp .Larr_m0_vt
.Larr_m0_vp_next:
    dec r14d
    jnz .Larr_m0_vp
    vzeroupper
    jmp .Larr_finish

.Larr_m0_scalar:
    mov r14d, r9d
.Larr_m0_sp:
    xor ecx, ecx
.Larr_m0_sl:
    vmovsd xmm5, [r11+rcx*8]
    vmulsd xmm5, xmm5, xmm0
    vaddsd xmm5, xmm5, [r12+rcx*8]
    vmulsd xmm5, xmm5, xmm1
    vaddsd xmm5, xmm5, xmm2
    vcmpsd xmm6, xmm5, xmm3, 1
    vblendvpd xmm5, xmm5, xmm3, xmm6
    vcmpsd xmm6, xmm4, xmm5, 1
    vblendvpd xmm5, xmm5, xmm4, xmm6
    vmovsd [r13+rcx*8], xmm5
    inc ecx
    cmp ecx, r8d
    jb .Larr_m0_sl
    dec r14d
    jnz .Larr_m0_sp
    jmp .Larr_finish

.Larr_m1:
    # Mode 1: UP_ARR_ORDERED_RED (strict scalar left-to-right)
    vmovsd xmm7, [rdi+80]          # init_acc
    mov r14d, r9d
.Larr_m1_p:
    xor ecx, ecx
.Larr_m1_l:
    vmovsd xmm5, [r11+rcx*8]
    vmulsd xmm5, xmm5, xmm0
    vaddsd xmm5, xmm5, [r12+rcx*8]
    vmulsd xmm5, xmm5, xmm1
    vaddsd xmm7, xmm7, xmm5
    vmovsd [r13+rcx*8], xmm7
    inc ecx
    cmp ecx, r8d
    jb .Larr_m1_l
    dec r14d
    jnz .Larr_m1_p
    jmp .Larr_finish

.Larr_m2:
    # Mode 2: UP_ARR_BACKWARD_DIFF (descending i = n-1 .. 0)
    # Vector-safe iff !(dst < src < dst + n*8) && !(dst < aux < dst + n*8)
    lea rcx, [r8*8]
    mov rdx, r11
    sub rdx, r13
    cmp rdx, 0
    jle .Larr_m2_chk_aux
    cmp rdx, rcx
    jb .Larr_m2_scalar
.Larr_m2_chk_aux:
    mov rdx, r12
    sub rdx, r13
    cmp rdx, 0
    jle .Larr_m2_avx
    cmp rdx, rcx
    jb .Larr_m2_scalar

.Larr_m2_avx:
    vbroadcastsd ymm8, xmm0
    vxorpd ymm9, ymm9, ymm9
    vbroadcastsd ymm10, [rip+.Lc_signbit]
    mov r14d, r9d
.Larr_m2_vp:
    mov ecx, r8d
.Larr_m2_vl:
    cmp ecx, 4
    jb .Larr_m2_vt
    sub ecx, 4
    vmovupd ymm5, [r11+rcx*8]
    vmulpd ymm5, ymm5, ymm8
    vsubpd ymm5, ymm5, [r12+rcx*8]
    vcmppd ymm6, ymm5, ymm9, 1     # t2 < 0.0
    vxorpd ymm11, ymm5, ymm10      # -t2
    vblendvpd ymm5, ymm5, ymm11, ymm6
    vmovupd [r13+rcx*8], ymm5
    jmp .Larr_m2_vl
.Larr_m2_vt:
    test ecx, ecx
    jz .Larr_m2_vp_next
    dec ecx
    vmovsd xmm5, [r11+rcx*8]
    vmulsd xmm5, xmm5, xmm0
    vsubsd xmm5, xmm5, [r12+rcx*8]
    vcmpsd xmm6, xmm5, xmm9, 1
    vxorpd xmm11, xmm5, xmm10
    vblendvpd xmm5, xmm5, xmm11, xmm6
    vmovsd [r13+rcx*8], xmm5
    jmp .Larr_m2_vt
.Larr_m2_vp_next:
    dec r14d
    jnz .Larr_m2_vp
    vzeroupper
    jmp .Larr_finish

.Larr_m2_scalar:
    vxorpd xmm9, xmm9, xmm9
    vmovsd xmm10, [rip+.Lc_signbit]
    mov r14d, r9d
.Larr_m2_sp:
    mov ecx, r8d
.Larr_m2_sl:
    dec ecx
    vmovsd xmm5, [r11+rcx*8]
    vmulsd xmm5, xmm5, xmm0
    vsubsd xmm5, xmm5, [r12+rcx*8]
    vcmpsd xmm6, xmm5, xmm9, 1
    vxorpd xmm11, xmm5, xmm10
    vblendvpd xmm5, xmm5, xmm11, xmm6
    vmovsd [r13+rcx*8], xmm5
    test ecx, ecx
    jnz .Larr_m2_sl
    dec r14d
    jnz .Larr_m2_sp
    jmp .Larr_finish

.Larr_zero_n:
    vxorpd xmm7, xmm7, xmm7
    cmp eax, 1
    jne .Larr_finish
    vmovsd xmm7, [rdi+80]

.Larr_finish:
    xor eax, eax                   # bit_sum
    xor edx, edx                   # bit_xor
    movabs r14, 0x9e3779b185ebca87
    xor ecx, ecx
    xor r15d, r15d                 # (i+1) * C
.Larr_sum:
    cmp ecx, r8d
    jae .Larr_store_out
    add r15, r14
    mov rbx, [r13+rcx*8]
    add rax, rbx
    xor rbx, r15
    xor rdx, rbx
    inc ecx
    jmp .Larr_sum
.Larr_store_out:
    vmovsd [rsi], xmm7
    mov [rsi+8], rax
    mov [rsi+16], rdx
    mov [rsi+24], r10
    xor eax, eax
    jmp .Larr_ret
.Larr_bad:
    mov eax, 1
.Larr_ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

# =============================================================================
# 4. Seam D: uint32_t up_numeric_edges(const UpNumericIn *in, UpNumericOut *out)
#    Zero syscalls.
# =============================================================================
up_numeric_edges:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15

    test rdi, rdi
    jz .Lnum_bad
    test rsi, rsi
    jz .Lnum_bad
    mov r12d, [rdi+48]             # n
    cmp r12d, 65536
    ja .Lnum_bad
    mov r13d, [rdi+52]             # mode
    cmp r13d, 2
    ja .Lnum_bad
    test r12d, r12d
    jz .Lnum_valid
    cmp r13d, 2
    je .Lnum_chk_m2
    cmp qword ptr [rdi], 0         # xs
    je .Lnum_bad
    cmp qword ptr [rdi+8], 0       # ys
    je .Lnum_bad
    cmp qword ptr [rdi+32], 0      # dst_f
    je .Lnum_bad
    jmp .Lnum_valid
.Lnum_chk_m2:
    cmp qword ptr [rdi], 0
    je .Lnum_bad
    cmp qword ptr [rdi+16], 0      # ia
    je .Lnum_bad
    cmp qword ptr [rdi+24], 0      # ib
    je .Lnum_bad
    cmp qword ptr [rdi+32], 0      # dst_f
    je .Lnum_bad
    cmp qword ptr [rdi+40], 0      # dst_i
    je .Lnum_bad
.Lnum_valid:
    mov rbx, rdi                   # in
    mov rbp, rsi                   # out
    xor eax, eax
    mov [rbp], rax
    mov [rbp+8], rax
    mov [rbp+16], rax
    mov [rbp+24], rax

    xor r14d, r14d                 # i = 0
    cmp r13d, 2
    je .Lnum_m2_loop

    # Modes 0 & 1: pow_f64
.Lnum_pow_loop:
    cmp r14d, r12d
    jae .Lnum_done_ok
    mov rax, [rbx]
    vmovsd xmm0, [rax+r14*8]
    mov rax, [rbx+8]
    vmovsd xmm1, [rax+r14*8]
    call .Lpow_f64
    # Canonicalize NaN
    vmovq rsi, xmm0
    movabs rcx, 0x7fffffffffffffff
    mov rax, rsi
    and rax, rcx
    movabs rdx, 0x7ff0000000000000
    cmp rax, rdx
    jbe .Lnum_pow_not_nan
    movabs rsi, 0x7ff8000000000000
    vmovq xmm0, rsi
.Lnum_pow_not_nan:
    mov rcx, [rbx+32]
    mov [rcx+r14*8], rsi
    # Check exact i64 float
    cmp rax, rdx
    jae .Lnum_pow_not_int          # inf or NaN
    vroundsd xmm2, xmm0, xmm0, 11
    vucomisd xmm2, xmm0
    jne .Lnum_pow_not_int
    vucomisd xmm0, [rip+.Lc_n2p63]
    jb .Lnum_pow_not_int
    vucomisd xmm0, [rip+.Lc_2p63]
    jae .Lnum_pow_not_int
    inc qword ptr [rbp+16]
.Lnum_pow_not_int:
    test r13d, r13d
    jz .Lnum_pow_mix
    # Mode 1: 12-bit rounded digest (NaN stays canonical)
    cmp rax, rdx
    ja .Lnum_pow_mix
    add rsi, 0x800
    and rsi, -4096
.Lnum_pow_mix:
    mov rdi, [rbp]
    call .Lmix64
    mov [rbp], rax
    inc r14d
    jmp .Lnum_pow_loop

    # Mode 2: sar64, floor/ceil, forTrips
.Lnum_m2_loop:
    cmp r14d, r12d
    jae .Lnum_done_ok
    mov rax, [rbx+16]
    mov r15, [rax+r14*8]           # a
    mov rax, [rbx+24]
    mov rcx, [rax+r14*8]           # b
    test rcx, rcx
    jz .Lnum_div_zero
    push rcx                       # save b on stack
    mov rdi, r15
    mov rsi, rcx
    call .Lsar64
    push rax                       # save sh on stack

    mov rax, [rbx]
    vmovsd xmm0, [rax+r14*8]       # x
    vroundsd xmm1, xmm0, xmm0, 9   # fl = floor(x)
    vroundsd xmm2, xmm0, xmm0, 10  # ce = ceil(x)
    vaddsd xmm3, xmm1, xmm2        # sum_f = fl + ce
    mov rax, [rbx+32]
    vmovsd [rax+r14*8], xmm3

    # Canonicalize sum_f for hash_f
    vmovq rsi, xmm3
    movabs rdx, 0x7fffffffffffffff
    mov rax, rsi
    and rax, rdx
    movabs r8, 0x7ff0000000000000
    cmp rax, r8
    jbe .Lnum_sf_ok
    movabs rsi, 0x7ff8000000000000
.Lnum_sf_ok:
    mov rdi, [rbp]
    call .Lmix64
    mov [rbp], rax

    # Reload x, fl, ce (xmm0-2 untouched by .Lmix64)
    # Check fl exact i64
    xor r8d, r8d                   # tag = 0
    xor r9, r9                     # fi = 0
    vmovq rax, xmm1
    movabs rdx, 0x7fffffffffffffff
    and rax, rdx
    movabs rcx, 0x7ff0000000000000
    cmp rax, rcx
    jae .Lnum_chk_ce
    vucomisd xmm1, [rip+.Lc_n2p63]
    jb .Lnum_chk_ce
    vucomisd xmm1, [rip+.Lc_2p63]
    jae .Lnum_chk_ce
    vcvttsd2si r9, xmm1
    or r8d, 1
    inc qword ptr [rbp+16]
.Lnum_chk_ce:
    xor r10, r10                   # ci = 0
    vmovq rax, xmm2
    and rax, rdx
    cmp rax, rcx
    jae .Lnum_trips
    vucomisd xmm2, [rip+.Lc_n2p63]
    jb .Lnum_trips
    vucomisd xmm2, [rip+.Lc_2p63]
    jae .Lnum_trips
    vcvttsd2si r10, xmm2
    or r8d, 2
    inc qword ptr [rbp+16]

.Lnum_trips:
    # Pop sh -> r11, b -> rcx
    pop r11                        # sh
    pop rcx                        # b
    xor eax, eax                   # trips = 0
    vucomisd xmm0, xmm0            # isNaN(x)?
    jp .Lnum_trips_done
    test rcx, rcx
    js .Lnum_trips_neg
    # b > 0
    vucomisd xmm0, [rip+.Lc_n2p63]
    jb .Lnum_trips_done
    movabs rdx, 0x7fffffffffffffff # INT64_MAX
    vucomisd xmm0, [rip+.Lc_2p63]
    jae .Lnum_tp_cmp
    vcvttsd2si rdx, xmm1           # floor(x)
.Lnum_tp_cmp:
    cmp r15, rdx
    jg .Lnum_trips_done
    mov rax, rdx
    sub rax, r15                   # unsigned diff = lim - a
    xor edx, edx
    div rcx
    inc rax
    jmp .Lnum_trips_done
.Lnum_trips_neg:
    # b < 0
    vucomisd xmm0, [rip+.Lc_2p63]
    jae .Lnum_trips_done
    movabs rdx, 0x8000000000000000 # INT64_MIN
    vucomisd xmm0, [rip+.Lc_n2p63]
    jb .Lnum_tn_cmp
    vcvttsd2si rdx, xmm2           # ceil(x)
.Lnum_tn_cmp:
    cmp r15, rdx
    jl .Lnum_trips_done
    mov rax, r15
    sub rax, rdx                   # unsigned diff = a - lim
    neg rcx                        # unsigned step = -b
    xor edx, edx
    div rcx
    inc rax
.Lnum_trips_done:
    # res = (sh ^ (fi*3) ^ (ci*5) ^ trips) + tag
    lea rdx, [r9+r9*2]
    xor r11, rdx
    lea rdx, [r10+r10*4]
    xor r11, rdx
    xor r11, rax
    add r11, r8
    mov rax, [rbx+40]
    mov [rax+r14*8], r11
    mov rdi, [rbp+8]
    mov rsi, r11
    call .Lmix64
    mov [rbp+8], rax
    inc r14d
    jmp .Lnum_m2_loop

.Lnum_div_zero:
    mov [rbp+24], r14d
    mov eax, 5                     # UP_DIV_ZERO
    jmp .Lnum_ret
.Lnum_done_ok:
    mov [rbp+24], r12d
    xor eax, eax
    jmp .Lnum_ret
.Lnum_bad:
    mov eax, 1
.Lnum_ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# =============================================================================
# 5. Composed Driver: uint32_t up_composed_session(const UpComposedIn *in, UpComposedOut *out)
# =============================================================================
.Lrec_fold_fn:
    # edi = depth, rsi = s -> rax
    test edi, edi
    jnz .Lrf_rec
    movabs rax, 0x517cc1b727220a95
    xor rax, rsi
    ret
.Lrf_rec:
    push rbx
    mov ebx, edi
    dec edi
    movabs rax, 6364136223846793005
    imul rsi, rax
    movabs rax, 1442695040888963407
    add rsi, rax
    call .Lrec_fold_fn
    mov rdi, rax
    mov esi, ebx
    call .Lmix64
    pop rbx
    ret

up_composed_session:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 10888
    # Stack frame:
    #   [rsp+0..63]:      cells[4] (64 B)
    #   [rsp+64..95]:     Table hdr (32 B)
    #   [rsp+96..9311]:   inline rec store (64 * 144 = 9216 B)
    #   [rsp+9312..9823]: inline buf (64 * 8 = 512 B)
    #   [rsp+9824..10335]: inline tbl slots? Wait: 16 slots = 512 B! Let's use 16 slots or mmap for n>16!
    #   Let's check: 64*144=9216, 64*8=512, 64*32=2048 -> total 11776 B (well under 32 KiB stack!).
    #   Let's adjust stack layout cleanly:
    #   Wait: let's re-use rsp+10336..10887 for locals!
    #   [rsp+10336]: in ptr
    #   [rsp+10344]: out ptr
    #   [rsp+10352]: rec_ptr
    #   [rsp+10360]: buf_ptr
    #   [rsp+10368]: mmap_ptr (0 if stack)
    #   [rsp+10376]: mmap_len
    #   [rsp+10384]: round r (u64)
    #   [rsp+10392]: ph
    #   [rsp+10400]: absent
    #   [rsp+10408]: aliases
    #   [rsp+10416]: cd

    test rdi, rdi
    jz .Lcmp_bad_early
    test rsi, rsi
    jz .Lcmp_bad_early
    mov eax, [rdi]                 # rounds
    cmp eax, 256
    ja .Lcmp_bad_early
    mov ecx, [rdi+4]               # n
    cmp ecx, 4096
    ja .Lcmp_bad_early
    mov rdx, rax
    imul rdx, rcx
    cmp rdx, 262144
    ja .Lcmp_bad_early
    mov r8d, [rdi+8]               # depth_limit
    cmp r8d, 256
    ja .Lcmp_bad_early
    mov r9d, [rdi+12]              # req_depth
    cmp r9d, 512
    ja .Lcmp_bad_early
    cmp dword ptr [rdi+20], 3      # fault
    ja .Lcmp_bad_early

    # Zero *out (48 bytes)
    xor r10d, r10d
    mov [rsi], r10
    mov [rsi+8], r10
    mov [rsi+16], r10
    mov [rsi+24], r10
    mov [rsi+32], r10
    mov [rsi+40], r10

    # Check depth limit
    cmp r9d, r8d
    ja .Lcmp_depth_err

    mov [rsp+10336], rdi
    mov [rsp+10344], rsi
    mov qword ptr [rsp+10368], 0
    mov qword ptr [rsp+10376], 0
    mov qword ptr [rsp+64], 0
    mov qword ptr [rsp+72], 0
    mov qword ptr [rsp+80], 0
    mov qword ptr [rsp+88], 0

    test eax, eax
    jz .Lcmp_ok_empty

    # Allocate round buffers once (stack if n <= 16, else single mmap for recs + buf + 1024-slot tbl!)
    cmp ecx, 16
    ja .Lcmp_need_mmap
    lea rax, [rsp+96]
    mov [rsp+10352], rax
    lea rax, [rsp+9312]
    mov [rsp+10360], rax
    lea rax, [rsp+9824]
    mov [rsp+64], rax
    mov dword ptr [rsp+72], 16
    jmp .Lcmp_start_rounds

.Lcmp_need_mmap:
    # Single mmap: n*144 + n*8 + 1024*32 (32768 B for table of up to 384 entries)
    imul rdi, rcx, 152
    add rdi, 32768 + 4095
    and rdi, -4096
    mov [rsp+10376], rdi
    call .Lmmap_anon
    test rax, rax
    jz .Lcmp_oom
    mov [rsp+10368], rax
    mov [rsp+10352], rax           # rec_ptr
    mov r8, [rsp+10336]
    mov ecx, [r8+4]
    imul rdx, rcx, 144
    add rdx, rax
    mov [rsp+10360], rdx           # buf_ptr
    lea rdx, [rdx+rcx*8]
    mov [rsp+64], rdx              # table slots (1024 slots, owned by outer mmap -> is_mmap=0!)
    mov dword ptr [rsp+72], 1024

.Lcmp_start_rounds:
    mov qword ptr [rsp+10384], 1   # r = 1
.Lcmp_round_loop:
    mov r12, [rsp+10336]           # in
    mov r13, [rsp+10344]           # out
    mov eax, [r12]                 # rounds
    cmp [rsp+10384], rax
    ja .Lcmp_done_ok

    # ---- Step 1: Object store ----
    xor eax, eax
    mov rdi, rsp
    mov ecx, 8
    rep stosq                      # zero cells[4]
    mov qword ptr [rsp+10392], 0   # ph
    mov qword ptr [rsp+10400], 0   # absent
    mov qword ptr [rsp+10408], 0   # aliases
    mov qword ptr [rsp+10416], 0   # cd

    mov r14d, [r12+4]              # n
    mov r15d, [r12+16]             # seed (zero-extended to u64)
    mov rbx, [rsp+10352]           # rec_ptr
    xor ebp, ebp                   # j = 0
.Lcmp_s1_cr:
    cmp ebp, r14d
    jae .Lcmp_s1_apply_init
    mov rax, [rsp+10384]           # r
    imul r8, rax, 31
    add r8, r15
    imul r9, rbp, 13
    add r8, r9
    and r8d, 0xffff                # mask
    imul r9, rax, 17
    add r9, r15
    lea r10, [rbp+rbp*4]
    add r9, r10                    # ival
    imul r10, rax, 11
    add r10, r15
    lea r11, [rbp+rbp*2]
    add r10, r11
    and r10d, 255
    sub r10d, 128
    vcvtsi2sd xmm0, xmm0, r10d
    vmulsd xmm0, xmm0, [rip+.Lc_qtr] # fval

    imul r11, rbp, 144
    add r11, rbx
    mov [r11], r8w
    xor ecx, ecx
.Lcmp_s1_ci:
    bt r8d, ecx
    jnc .Lcmp_s1_ci_n
    imul rdx, rcx, 17
    add rdx, r9
    mov [r11+16+rcx*8], rdx
.Lcmp_s1_ci_n:
    inc ecx
    cmp ecx, 8
    jb .Lcmp_s1_ci
    vmovsd xmm2, [rip+.Lc_qtr]
    xor ecx, ecx
.Lcmp_s1_cf:
    lea eax, [ecx+8]
    bt r8d, eax
    jnc .Lcmp_s1_cf_n
    vcvtsi2sd xmm1, xmm1, ecx
    vmulsd xmm1, xmm1, xmm2
    vaddsd xmm1, xmm0, xmm1
    vmovsd [r11+80+rcx*8], xmm1
.Lcmp_s1_cf_n:
    inc ecx
    cmp ecx, 8
    jb .Lcmp_s1_cf
    inc ebp
    jmp .Lcmp_s1_cr

.Lcmp_s1_apply_init:
    xor ebp, ebp                   # j = 0
.Lcmp_s1_ap:
    cmp ebp, r14d
    jae .Lcmp_s1_fin
    mov eax, ebp
    and eax, 3                     # h = j & 3
    test eax, eax
    jnz .Lcmp_s1_aux_ne
    mov r8d, ebp                   # aux_rec = j
    jmp .Lcmp_s1_aux_ok
.Lcmp_s1_aux_ne:
    mov r8d, ebp
    xor r8d, 1
    cmp r8d, r14d
    jb .Lcmp_s1_aux_ok
    xor r8d, r8d                   # (j ^ 1) % n when j == n-1 and n is odd -> j^1 == n -> 0!
.Lcmp_s1_aux_ok:
    cmp ebp, r8d
    jne .Lcmp_s1_noal
    inc qword ptr [rsp+10408]
.Lcmp_s1_noal:
    mov r9d, ebp
    shr r9d, 2
    and r9d, 3
    shl r9d, 4
    lea r9, [rsp+r9]               # cell ptr
    imul rcx, rbp, 144
    add rcx, rbx                   # rec
    imul r8, r8, 144
    add r8, rbx                    # aux_r
    cmp eax, 1
    jb .Lcmp_h0
    je .Lcmp_h1
    cmp eax, 2
    je .Lcmp_h2
    # h == 3
    movzx r10d, word ptr [rcx]
    xor r11d, r11d
.Lcmp_h3_l:
    bt r10d, r11d
    jnc .Lcmp_h3_a
    mov rsi, [rcx+16+r11*8]
    mov rax, r11
    shl rax, 56
    xor rsi, rax
    mov rdi, [rsp+10392]
    call .Lmix64
    mov [rsp+10392], rax
    jmp .Lcmp_h3_n
.Lcmp_h3_a:
    inc qword ptr [rsp+10400]
    mov esi, 0xa5a50000
    or esi, r11d
    mov rdi, [rsp+10392]
    call .Lmix64
    mov [rsp+10392], rax
.Lcmp_h3_n:
    inc r11d
    cmp r11d, 16
    jb .Lcmp_h3_l
    mov rdi, [rsp+10416]
    mov rsi, [r9]
    call .Lmix64
    mov rdi, rax
    mov rsi, [r9+8]
    call .Lmix64
    mov [rsp+10416], rax
    jmp .Lcmp_s1_ap_n
.Lcmp_h0:
    movzx r10d, word ptr [rcx]
    xor eax, eax
    bt r10d, 0
    jc .Lcmp_h0_0
    inc qword ptr [rsp+10400]
    jmp .Lcmp_h0_7c
.Lcmp_h0_0:
    mov rax, [rcx+16]
.Lcmp_h0_7c:
    xor edx, edx
    bt r10d, 7
    jc .Lcmp_h0_7
    inc qword ptr [rsp+10400]
    jmp .Lcmp_h0_d
.Lcmp_h0_7:
    mov rdx, [rcx+72]
.Lcmp_h0_d:
    add rax, rdx
    add rax, [r9]
    mov [r9], rax
    mov [r8+24], rax
    or word ptr [r8], 2
    jmp .Lcmp_s1_ap_n
.Lcmp_h1:
    movzx r10d, word ptr [rcx]
    vxorpd xmm0, xmm0, xmm0
    bt r10d, 8
    jc .Lcmp_h1_8
    inc qword ptr [rsp+10400]
    jmp .Lcmp_h1_15c
.Lcmp_h1_8:
    vmovsd xmm0, [rcx+80]
.Lcmp_h1_15c:
    vxorpd xmm1, xmm1, xmm1
    bt r10d, 15
    jc .Lcmp_h1_15
    inc qword ptr [rsp+10400]
    jmp .Lcmp_h1_d
.Lcmp_h1_15:
    vmovsd xmm1, [rcx+136]
.Lcmp_h1_d:
    vmulsd xmm0, xmm0, [rip+.Lc_1p25]
    vaddsd xmm0, xmm0, xmm1
    vaddsd xmm0, xmm0, [r9+8]
    vmovsd [r9+8], xmm0
    vmovsd [r8+88], xmm0
    or word ptr [r8], 512
    jmp .Lcmp_s1_ap_n
.Lcmp_h2:
    movzx r10d, word ptr [rcx]
    xor eax, eax
    bt r10d, 3
    jc .Lcmp_h2_a
    inc qword ptr [rsp+10400]
    jmp .Lcmp_h2_bc
.Lcmp_h2_a:
    mov rax, [rcx+40]
.Lcmp_h2_bc:
    movzx r11d, word ptr [r8]
    xor edx, edx
    bt r11d, 1
    jc .Lcmp_h2_b
    inc qword ptr [rsp+10400]
    jmp .Lcmp_h2_d
.Lcmp_h2_b:
    mov rdx, [r8+24]
.Lcmp_h2_d:
    lea rax, [rax+rax*2]
    add rax, rdx
    add rax, [r9]
    xor [r9], rax
    mov [rcx+48], rax
    or word ptr [rcx], 16
.Lcmp_s1_ap_n:
    inc ebp
    jmp .Lcmp_s1_ap

.Lcmp_s1_fin:
    mov rdi, [rsp+10416]
    mov esi, r14d
    call .Lmix64
    mov [rsp+10416], rax
    xor ebp, ebp
.Lcmp_s1_fc:
    mov ecx, ebp
    shl ecx, 4
    mov rdi, [rsp+10416]
    mov rsi, [rsp+rcx]
    call .Lmix64
    mov rdi, rax
    mov ecx, ebp
    shl ecx, 4
    mov rsi, [rsp+rcx+8]
    call .Lmix64
    mov [rsp+10416], rax
    inc ebp
    cmp ebp, 4
    jb .Lcmp_s1_fc
    mov rsi, [rsp+10392]
    xor rsi, [rsp+10416]
    xor rsi, [rsp+10400]
    xor rsi, [rsp+10408]
    mov rdi, [r13]
    call .Lmix64
    mov [r13], rax

    # ---- Step 2: Sparse map & border ----
    # Reset table in place (zero slots)
    mov rdi, [rsp+64]
    mov ecx, [rsp+72]
    shl ecx, 2                     # qwords
    xor eax, eax
    rep stosq
    mov dword ptr [rsp+76], 0      # count = 0
    mov dword ptr [rsp+80], 0      # used = 0

    mov ebx, r14d
    cmp ebx, 256
    jbe .Lcmp_s2_m_ok
    mov ebx, 256
.Lcmp_s2_m_ok:
    # Insert k = 2..m
    mov ebp, 2
.Lcmp_s2_ins:
    cmp ebp, ebx
    ja .Lcmp_s2_sp
    mov rax, [rsp+10384]
    imul rcx, rax, 17
    add rcx, r15
    lea rdx, [rbp+rbp*4]
    add rcx, rdx
    lea rdi, [rsp+64]
    mov esi, ebp
    mov edx, 1
    mov r8d, 1
    call .Ltbl_set
    test eax, eax
    jnz .Lcmp_oom
    inc ebp
    jmp .Lcmp_s2_ins

.Lcmp_s2_sp:
    mov r14d, ebx
    shr r14d, 2                    # m/4
    mov ebp, 1
.Lcmp_s2_spl:
    cmp ebp, r14d
    ja .Lcmp_s2_del
    imul rsi, rbp, -4099
    lea rcx, [rbp+rbp*2]
    lea rdi, [rsp+64]
    mov edx, 1
    mov r8d, 1
    call .Ltbl_set
    test eax, eax
    jnz .Lcmp_oom
    lea rdi, [rsp+64]
    mov esi, ebp
    mov edx, 4                     # UP_STR
    mov ecx, ebp
    and ecx, 1
    mov r8d, 3                     # UP_BOOL
    call .Ltbl_set
    test eax, eax
    jnz .Lcmp_oom
    inc ebp
    jmp .Lcmp_s2_spl

.Lcmp_s2_del:
    mov r14d, ebx
    shr r14d, 1                    # m/2
    mov ebp, 11
.Lcmp_s2_dell:
    cmp ebp, r14d
    ja .Lcmp_s2_brd
    lea rdi, [rsp+64]
    mov esi, ebp
    mov edx, 1
    xor ecx, ecx
    xor r8d, r8d
    call .Ltbl_set
    add ebp, 11
    jmp .Lcmp_s2_dell

.Lcmp_s2_brd:
    lea rdi, [rsp+64]
    call .Ltbl_border
    add [r13+32], rax              # border_sum += b
    mov rdi, [r13+8]
    mov rsi, rax
    call .Lmix64
    mov [r13+8], rax

    # Read keys 1, 2, m, -4099
    lea rdi, [rsp+64]
    mov esi, 1
    mov edx, 1
    call .Ltbl_get
    shl rdx, 56
    xor rax, rdx
    mov rdi, [r13+8]
    mov rsi, rax
    call .Lmix64
    mov [r13+8], rax

    lea rdi, [rsp+64]
    mov esi, 2
    mov edx, 1
    call .Ltbl_get
    shl rdx, 56
    xor rax, rdx
    mov rdi, [r13+8]
    mov rsi, rax
    call .Lmix64
    mov [r13+8], rax

    lea rdi, [rsp+64]
    mov esi, ebx
    mov edx, 1
    call .Ltbl_get
    shl rdx, 56
    xor rax, rdx
    mov rdi, [r13+8]
    mov rsi, rax
    call .Lmix64
    mov [r13+8], rax

    lea rdi, [rsp+64]
    mov rsi, -4099
    mov edx, 1
    call .Ltbl_get
    shl rdx, 56
    xor rax, rdx
    mov rdi, [r13+8]
    mov rsi, rax
    call .Lmix64
    mov [r13+8], rax

    mov eax, [r12+20]              # fault
    cmp eax, 1
    je .Lcmp_key_nil
    cmp eax, 2
    je .Lcmp_key_nan

    # ---- Step 3: Directional stencil ----
    mov r14d, [r12+4]              # n
    mov rbx, [rsp+10360]           # buf
    vmovsd xmm2, [rip+.Lc_eighth]  # 0.125
    mov rax, [rsp+10384]
    imul r8, rax, 29
    add r8, r15
    xor ecx, ecx
.Lcmp_s3_fill:
    cmp ecx, r14d
    jae .Lcmp_s3_upd
    imul r9, rcx, 7
    add r9, r8
    and r9d, 1023
    sub r9d, 512
    vcvtsi2sd xmm0, xmm0, r9d
    vmulsd xmm0, xmm0, xmm2
    vmovsd [rbx+rcx*8], xmm0
    inc ecx
    jmp .Lcmp_s3_fill

.Lcmp_s3_upd:
    cmp r14d, 2
    jb .Lcmp_s3_sum
    vmovsd xmm3, [rip+.Lc_0p75]
    xor ecx, ecx
    lea edx, [r14d-1]
.Lcmp_s3_ul:
    vmovsd xmm0, [rbx+rcx*8]
    vmulsd xmm0, xmm0, xmm3
    vaddsd xmm0, xmm0, xmm2
    vmovsd [rbx+rcx*8+8], xmm0
    inc ecx
    cmp ecx, edx
    jb .Lcmp_s3_ul

.Lcmp_s3_sum:
    vxorpd xmm0, xmm0, xmm0
    xor ecx, ecx
.Lcmp_s3_sl:
    cmp ecx, r14d
    jae .Lcmp_s3_fin
    vaddsd xmm0, xmm0, [rbx+rcx*8]
    inc ecx
    jmp .Lcmp_s3_sl
.Lcmp_s3_fin:
    mov rdi, [r13+16]
    vmovq rsi, xmm0
    call .Lmix64
    mov [r13+16], rax

    # ---- Step 4: Numeric & bounded recursion ----
    mov ebx, r14d
    cmp ebx, 32
    jbe .Lcmp_s4_q_ok
    mov ebx, 32
.Lcmp_s4_q_ok:
    xor ebp, ebp                   # k = 0..q-1
.Lcmp_s4_loop:
    cmp ebp, ebx
    jae .Lcmp_s4_rec
    # k % 7
    mov eax, ebp
    xor edx, edx
    mov ecx, 7
    div ecx                        # edx = k % 7
    cmp edx, 6
    je .Lcmp_s4_sqrt
    mov eax, ebp
    and eax, 7
    inc eax
    vcvtsi2sd xmm0, xmm0, eax
    vmulsd xmm0, xmm0, [rip+.Lc_half]
    sub edx, 3
    vcvtsi2sd xmm1, xmm1, edx
    jmp .Lcmp_s4_pow
.Lcmp_s4_sqrt:
    mov eax, ebp
    and eax, 3
    inc eax
    imul eax, eax
    vcvtsi2sd xmm0, xmm0, eax
    vmovsd xmm1, [rip+.Lc_half]
.Lcmp_s4_pow:
    call .Lpow_f64
    vmovq rsi, xmm0
    mov rdi, [r13+24]
    call .Lmix64
    mov [r13+24], rax

    # sh = sar64((seed + r*19 + k) * -97, (k % 15) - 5)
    mov rax, [rsp+10384]
    imul rdi, rax, 19
    add rdi, r15
    add rdi, rbp
    imul rdi, rdi, -97
    mov eax, ebp
    xor edx, edx
    mov ecx, 15
    div ecx
    sub edx, 5
    movsx rsi, edx
    call .Lsar64
    mov rdi, [r13+24]
    mov rsi, rax
    call .Lmix64
    mov [r13+24], rax
    inc ebp
    jmp .Lcmp_s4_loop

.Lcmp_s4_rec:
    mov edi, [r12+12]              # req_depth
    mov rax, [rsp+10384]
    mov rcx, 0x9e3779b1
    imul rax, rcx
    xor rax, r15
    mov rsi, rax
    call .Lrec_fold_fn
    mov rdi, [r13+40]
    mov rsi, rax
    call .Lmix64
    mov [r13+40], rax

    # ---- Step 5: fault == 3 transient 256 KiB mmap check on r == 1 ----
    cmp dword ptr [r12+20], 3
    jne .Lcmp_round_next
    cmp qword ptr [rsp+10384], 1
    jne .Lcmp_round_next
    mov edi, 262144
    call .Lmmap_anon
    test rax, rax
    jz .Lcmp_oom
    mov rdi, rax
    mov esi, 262144
    call .Lmunmap_anon

.Lcmp_round_next:
    inc qword ptr [rsp+10384]
    jmp .Lcmp_round_loop

.Lcmp_done_ok:
    xor ebx, ebx
    jmp .Lcmp_cleanup
.Lcmp_key_nil:
    mov ebx, 3
    jmp .Lcmp_zero_err
.Lcmp_key_nan:
    mov ebx, 4
    jmp .Lcmp_zero_err
.Lcmp_oom:
    mov ebx, 2
.Lcmp_zero_err:
    mov rsi, [rsp+10344]
    xor eax, eax
    mov [rsi], rax
    mov [rsi+8], rax
    mov [rsi+16], rax
    mov [rsi+24], rax
    mov [rsi+32], rax
    mov [rsi+40], rax
.Lcmp_cleanup:
    cmp dword ptr [rsp+84], 0      # if table rehashed to its own mmap
    je .Lcmp_free_outer
    mov rdi, [rsp+64]
    mov rsi, [rsp+88]
    call .Lmunmap_anon
.Lcmp_free_outer:
    mov rdi, [rsp+10368]
    mov rsi, [rsp+10376]
    call .Lmunmap_anon
    mov eax, ebx
    jmp .Lcmp_epilog
.Lcmp_ok_empty:
    xor eax, eax
    jmp .Lcmp_epilog
.Lcmp_depth_err:
    mov eax, 6
    jmp .Lcmp_epilog
.Lcmp_bad_early:
    mov eax, 1
.Lcmp_epilog:
    add rsp, 10888
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# -----------------------------------------------------------------------------
# Read-only IEEE-754 constants (zero writable static data!)
# -----------------------------------------------------------------------------
.section .rodata
.p2align 3
.Lc_one:       .double 1.0
.Lc_half:      .double 0.5
.Lc_qtr:       .double 0.25
.Lc_eighth:    .double 0.125
.Lc_0p75:      .double 0.75
.Lc_1p25:      .double 1.25
.Lc_signbit:   .quad 0x8000000000000000
.Lc_2p54:      .quad 0x4350000000000000
.Lc_2p63:      .quad 0x43e0000000000000
.Lc_n2p63:     .quad 0xc3e0000000000000
.Lc_2p1023:    .quad 0x7fe0000000000000
.Lc_2m1022:    .quad 0x0010000000000000
.Lc_sqrt2:     .quad 0x3ff6a09e667f3bcd
.Lc_split:     .quad 0x41a0000002000000 # 2^27 + 1 = 134217729.0
.Lc_invln2_hi: .quad 0x3ff7154760000000 # exact 26-bit hi of 1/ln(2)
.Lc_invln2_lo: .quad 0x3e54ae0bf85ddf44 # 1/ln(2) - hi
.Lc_ln2:       .quad 0x3fe62e42fefa39ef
.Lc_ovf_lim:   .double 1025.0
.Lc_udf_lim:   .double -1076.0
.Lc_inv3:      .double 0.33333333333333333333
.Lc_inv5:      .double 0.2
.Lc_inv7:      .double 0.14285714285714285714
.Lc_inv9:      .double 0.11111111111111111111
.Lc_inv11:     .double 0.09090909090909090909
.Lc_inv13:     .double 0.07692307692307692308
.Lc_inv15:     .double 0.06666666666666666667
.Lc_inv17:     .double 0.05882352941176470588
.Lc_inv19:     .double 0.05263157894736842105
.Lc_f3:        .double 0.16666666666666666667
.Lc_f4:        .double 0.04166666666666666667
.Lc_f5:        .double 0.00833333333333333333
.Lc_f6:        .double 0.00138888888888888889
.Lc_f7:        .double 0.00019841269841269841
.Lc_f8:        .double 0.00002480158730158730
.Lc_f9:        .double 0.00000275573192239859
.Lc_f10:       .double 0.00000027557319223986
.Lc_f11:       .double 0.00000002505210838544
.Lc_f12:       .double 0.00000000208767569878
.Lc_f13:       .double 0.00000000016059043837

.section .note.GNU-stack,"",@progbits
