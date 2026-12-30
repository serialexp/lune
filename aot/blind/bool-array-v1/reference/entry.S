# Handwritten x86-64-v3 reference for bool-array-v1.
# Freestanding, 0 B writable static, <= 12 KiB .text, <= 4 KiB .rodata.
# Exports: ba_bulk_fill, ba_strided_sweep, ba_dynamic_ops, ba_round_churn.
.intel_syntax noprefix
.text

# ----------------------------------------------------------------------------
# .Ldo_mmap(rdi = aligned_len) -> rax = ptr (or 0 on failure)
# Preserves rbx, rbp, r12-r15.
# ----------------------------------------------------------------------------
.p2align 4
.Ldo_mmap:
    mov rsi, rdi
    xor edi, edi
    mov edx, 3                     # PROT_READ | PROT_WRITE
    mov r10d, 34                   # MAP_PRIVATE | MAP_ANONYMOUS
    mov r8, -1
    xor r9d, r9d
    mov eax, 9                     # SYS_mmap
    syscall
    cmp rax, -4095
    jae .Ldo_mmap_fail
    ret
.Ldo_mmap_fail:
    xor eax, eax
    ret

# ----------------------------------------------------------------------------
# .Ldo_munmap(rdi = ptr, rsi = aligned_len)
# Preserves rbx, rbp, r12-r15.
# ----------------------------------------------------------------------------
.p2align 4
.Ldo_munmap:
    test rdi, rdi
    jz .Ldo_munmap_ret
    test rsi, rsi
    jz .Ldo_munmap_ret
    mov eax, 11                    # SYS_munmap
    syscall
.Ldo_munmap_ret:
    ret

# ----------------------------------------------------------------------------
# .Lfill_bytes(rdi = dst, rsi = count, edx = byte_val)
# Fills dst[0..count-1] with dl. Preserves rbx, rbp, r12-r15.
# Executes vzeroupper before returning if YMM is used.
# ----------------------------------------------------------------------------
.p2align 4
.Lfill_bytes:
    test rsi, rsi
    jz .Lfb_done
    cmp rsi, 32
    jb .Lfb_small
    vmovd xmm0, edx
    vpbroadcastb ymm0, xmm0
    cmp rsi, 128
    jb .Lfb_vec32
.p2align 4
.Lfb_vec128:
    vmovdqu [rdi], ymm0
    vmovdqu [rdi+32], ymm0
    vmovdqu [rdi+64], ymm0
    vmovdqu [rdi+96], ymm0
    add rdi, 128
    sub rsi, 128
    cmp rsi, 128
    jae .Lfb_vec128
.Lfb_vec32:
    cmp rsi, 32
    jb .Lfb_vec_tail
.p2align 4
.Lfb_vec32_loop:
    vmovdqu [rdi], ymm0
    add rdi, 32
    sub rsi, 32
    cmp rsi, 32
    jae .Lfb_vec32_loop
.Lfb_vec_tail:
    test rsi, rsi
    jz .Lfb_vzero
    vmovdqu [rdi+rsi-32], ymm0
.Lfb_vzero:
    vzeroupper
    ret
.Lfb_small:
    movzx eax, dl
    mov rcx, 0x0101010101010101
    imul rax, rcx
.Lfb_qword:
    cmp rsi, 8
    jb .Lfb_byte
    mov [rdi], rax
    add rdi, 8
    sub rsi, 8
    jmp .Lfb_qword
.Lfb_byte:
    test rsi, rsi
    jz .Lfb_done
.Lfb_byte_loop:
    mov [rdi], al
    inc rdi
    dec rsi
    jnz .Lfb_byte_loop
.Lfb_done:
    ret

# ----------------------------------------------------------------------------
# .Lcount_and_border(rdi = buf, rsi = n)
# -> rax = border(S), rdx = true_count, rcx = false_count
# Single AVX2 pass grouped by power-of-two intervals computes true_count,
# false_count, and P, followed by O(log n) binary search for border(S).
# Preserves rbx, rbp, r12-r15. Executes vzeroupper before returning.
# ----------------------------------------------------------------------------
.p2align 4
.Lcount_and_border:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                   # buf
    mov r13, rsi                   # n
    xor r8d, r8d                   # true_count
    xor r9d, r9d                   # false_count
    xor r10d, r10d                 # best_P
    test r13, r13
    jz .Lcb_done

    mov eax, 2
    vmovd xmm1, eax
    vpbroadcastb ymm1, xmm1        # ymm1 = BA_TRUE (2)
    mov eax, 1
    vmovd xmm2, eax
    vpbroadcastb ymm2, xmm2        # ymm2 = BA_FALSE (1)

    xor r14d, r14d                 # start (0-based)
    mov r15d, 8                    # P = 8

.p2align 4
.Lcb_interval:
    cmp r14, r13
    jae .Lcb_scan_done
    lea rbx, [r15-1]               # P - 1
    cmp rbx, r13
    cmova rbx, r13                 # end = min(n, P - 1)
    lea rdi, [r12+r14]             # ptr = buf + start
    mov rbp, rbx
    sub rbp, r14                   # len = end - start

    cmp rbp, 64
    jb .Lcb_chunk32
.p2align 4
.Lcb_chunk64:
    vmovdqu ymm0, [rdi]
    vpcmpeqb ymm3, ymm0, ymm1
    vpmovmskb eax, ymm3
    popcnt eax, eax
    add r8, rax
    vpcmpeqb ymm4, ymm0, ymm2
    vpmovmskb eax, ymm4
    popcnt eax, eax
    add r9, rax

    vmovdqu ymm0, [rdi+32]
    vpcmpeqb ymm3, ymm0, ymm1
    vpmovmskb eax, ymm3
    popcnt eax, eax
    add r8, rax
    vpcmpeqb ymm4, ymm0, ymm2
    vpmovmskb eax, ymm4
    popcnt eax, eax
    add r9, rax

    add rdi, 64
    sub rbp, 64
    cmp rbp, 64
    jae .Lcb_chunk64

.Lcb_chunk32:
    cmp rbp, 32
    jb .Lcb_tail
    vmovdqu ymm0, [rdi]
    vpcmpeqb ymm3, ymm0, ymm1
    vpmovmskb eax, ymm3
    popcnt eax, eax
    add r8, rax
    vpcmpeqb ymm4, ymm0, ymm2
    vpmovmskb eax, ymm4
    popcnt eax, eax
    add r9, rax
    add rdi, 32
    sub rbp, 32

.Lcb_tail:
    test rbp, rbp
    jz .Lcb_check_p
.p2align 4
.Lcb_tail_loop:
    movzx eax, byte ptr [rdi]
    cmp eax, 2
    sete cl
    movzx ecx, cl
    add r8, rcx
    cmp eax, 1
    sete cl
    movzx ecx, cl
    add r9, rcx
    inc rdi
    dec rbp
    jnz .Lcb_tail_loop

.Lcb_check_p:
    lea rax, [r8+r9]               # present count in [1, P - 1]
    mov rcx, r15
    shr rcx, 1                     # P / 2
    cmp rax, rcx
    cmova r10, r15                 # if present > P/2: best_P = P
    lea r14, [r15-1]               # next start = P - 1
    shl r15, 1                     # next P = 2 * P
    jmp .Lcb_interval

.Lcb_scan_done:
    vzeroupper
    # Compute border(S) using best_P (r10), buf (r12), n (r13)
    test r10, r10
    jz .Lcb_step3_zero
    # Check if index (best_P - 1) is absent
    lea rcx, [r10-1]               # k = best_P - 1
    cmp rcx, r13
    ja .Lcb_bsearch_p              # k > n => absent
    cmp byte ptr [r12+rcx-1], 0
    je .Lcb_bsearch_p              # absent
    # Present: Step 3 starting from i = best_P - 1
    mov r14, rcx                   # i = best_P - 1
    jmp .Lcb_step3_go

.Lcb_bsearch_p:
    xor r14d, r14d                 # lo = 0
    lea r15, [r10-1]               # hi = best_P - 1
    jmp .Lcb_bsearch

.Lcb_step3_zero:
    xor r14d, r14d                 # i = 0
.Lcb_step3_go:
    lea r15, [r14+1]               # j = i + 1
.p2align 4
.Lcb_exp_probe:
    cmp r15, r13
    ja .Lcb_bsearch                # j > n => absent
    cmp byte ptr [r12+r15-1], 0
    je .Lcb_bsearch
    mov r14, r15                   # i = j
    add r15, r15                   # j = 2 * j
    jmp .Lcb_exp_probe

.p2align 4
.Lcb_bsearch:
    mov rax, r15
    sub rax, r14
    cmp rax, 1
    jbe .Lcb_bsearch_done
    shr rax, 1
    add rax, r14                   # mid = lo + (hi - lo) / 2
    cmp rax, r13
    ja .Lcb_mid_absent
    cmp byte ptr [r12+rax-1], 0
    je .Lcb_mid_absent
    mov r14, rax
    jmp .Lcb_bsearch
.Lcb_mid_absent:
    mov r15, rax
    jmp .Lcb_bsearch

.Lcb_bsearch_done:
    mov rax, r14                   # border
    mov rdx, r8                    # true_count
    mov rcx, r9                    # false_count
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.Lcb_done:
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

# ----------------------------------------------------------------------------
# .Lmix_queries(rdi = buf, rsi = n, rdx = queries, rcx = query_count) -> rax = h
# Preserves rbx, rbp, r12-r15.
# ----------------------------------------------------------------------------
.p2align 4
.Lmix_queries:
    xor eax, eax                   # h = 0
    test rcx, rcx
    jz .Lmq_done
    mov r8, 0x9e3779b185ebca87
    mov r9, 0x517cc1b727220a95
.p2align 4
.Lmq_loop:
    mov r10, [rdx]
    dec r10                        # unsigned (q - 1)
    xor r11d, r11d
    cmp r10, rsi
    jae .Lmq_mix
    movzx r11d, byte ptr [rdi+r10]
.Lmq_mix:
    xor rax, r11
    imul rax, r8
    add rax, r9
    add rdx, 8
    dec rcx
    jnz .Lmq_loop
.Lmq_done:
    ret

# ============================================================================
# 1. uint32_t ba_bulk_fill(const BaBulkIn *in, BaBulkOut *out)
# ============================================================================
.p2align 6
.globl ba_bulk_fill
ba_bulk_fill:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    # Stack frame: 16448 B (6 pushes = 48 B; +8 ret = 56; sub 16456 -> aligned mod 16 = 0)
    #   [rsp+0..63]:    locals (mmap_ptr, aligned_len, total_writes)
    #   [rsp+64..16447]: 16384 B stack slab
    sub rsp, 16456
    mov r12, rdi                   # in
    mov r13, rsi                   # out
    test r12, r12
    jz .La_bad
    test r13, r13
    jz .La_bad

    mov r14d, [r12+24]             # n
    cmp r14d, 2000000
    ja .La_bad
    mov eax, [r12+28]              # fill_count
    cmp eax, 32
    ja .La_bad
    test eax, eax
    jz .La_chk_patch_ptr
    cmp qword ptr [r12+0], 0
    je .La_bad
.La_chk_patch_ptr:
    mov ecx, [r12+32]              # patch_count
    cmp ecx, 1024
    ja .La_bad
    test ecx, ecx
    jz .La_chk_query_ptr
    cmp qword ptr [r12+8], 0
    je .La_bad
.La_chk_query_ptr:
    mov edx, [r12+36]              # query_count
    cmp edx, 65536
    ja .La_bad
    test edx, edx
    jz .La_val_fills
    cmp qword ptr [r12+16], 0
    je .La_bad

.La_val_fills:
    mov rbx, [r12+0]               # fills
    mov ecx, [r12+28]              # fill_count
    xor r15d, r15d                 # total_fill_writes
    test ecx, ecx
    jz .La_val_patches
.p2align 4
.La_vf_loop:
    cmp dword ptr [rbx+12], 0      # pad == 0
    jne .La_bad
    cmp dword ptr [rbx+8], 2       # val <= 2
    ja .La_bad
    mov eax, [rbx+4]               # stop
    cmp eax, r14d                  # stop <= n
    ja .La_bad
    mov edx, [rbx+0]               # start
    cmp edx, eax
    ja .La_vf_next                 # start > stop => empty
    test edx, edx
    jz .La_bad                     # start >= 1 required
    sub eax, edx
    inc rax                        # stop - start + 1
    add r15, rax
    cmp r15, 4000000
    ja .La_bad
.La_vf_next:
    add rbx, 16
    dec ecx
    jnz .La_vf_loop

.La_val_patches:
    mov rbx, [r12+8]               # patches
    mov ecx, [r12+32]              # patch_count
    test ecx, ecx
    jz .La_alloc
    mov r8d, r14d                  # (u64)n
.p2align 4
.La_vp_loop:
    cmp dword ptr [rbx+12], 0      # pad == 0
    jne .La_bad
    cmp dword ptr [rbx+8], 2       # val <= 2
    ja .La_bad
    mov rax, [rbx+0]               # index (i64)
    dec rax
    cmp rax, r8                    # unsigned (index - 1) < n
    jae .La_bad
    add rbx, 16
    dec ecx
    jnz .La_vp_loop

.La_alloc:
    mov eax, [r12+32]
    add r15, rax                   # total writes = fill_writes + patch_count
    mov [rsp+16], r15
    mov qword ptr [rsp+0], 0       # mmap_ptr
    mov qword ptr [rsp+8], 0       # aligned_len

    test r14d, r14d
    jz .La_empty_n
    cmp r14d, 16384
    ja .La_do_mmap
    lea rbp, [rsp+64]              # buf = stack slab
    mov rdi, rbp
    mov rsi, r14
    xor edx, edx
    call .Lfill_bytes
    jmp .La_exec

.La_do_mmap:
    lea rdi, [r14+4095]
    and rdi, -4096
    mov [rsp+8], rdi
    call .Ldo_mmap
    test rax, rax
    jz .La_oom
    mov [rsp+0], rax
    mov rbp, rax                   # buf

.La_exec:
    # Apply fills
    mov rbx, [r12+0]
    mov r15d, [r12+28]
    test r15d, r15d
    jz .La_apply_patches
.p2align 4
.La_af_loop:
    mov eax, [rbx+0]               # start
    mov ecx, [rbx+4]               # stop
    cmp eax, ecx
    ja .La_af_next
    sub ecx, eax
    inc rcx                        # len = stop - start + 1
    lea rdi, [rbp+rax-1]
    mov rsi, rcx
    mov edx, [rbx+8]
    call .Lfill_bytes
.La_af_next:
    add rbx, 16
    dec r15d
    jnz .La_af_loop

.La_apply_patches:
    mov rbx, [r12+8]
    mov ecx, [r12+32]
    test ecx, ecx
    jz .La_finish
.p2align 4
.La_ap_loop:
    mov rax, [rbx+0]               # index (1..n)
    mov edx, [rbx+8]
    mov [rbp+rax-1], dl
    add rbx, 16
    dec ecx
    jnz .La_ap_loop

.La_finish:
    mov rdi, rbp
    mov rsi, r14
    call .Lcount_and_border        # rax=border, rdx=true, rcx=false
    mov [r13+0], rax
    mov [r13+8], rdx
    mov [r13+16], rcx

    mov rdi, rbp
    mov rsi, r14
    mov rdx, [r12+16]
    mov ecx, [r12+36]
    call .Lmix_queries
    mov [r13+24], rax
    mov rax, [rsp+16]
    mov [r13+32], rax

    mov rdi, [rsp+0]
    mov rsi, [rsp+8]
    call .Ldo_munmap
    xor eax, eax
    add rsp, 16456
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.La_empty_n:
    xor eax, eax
    mov [r13+0], rax
    mov [r13+8], rax
    mov [r13+16], rax
    mov [r13+32], rax
    xor edi, edi
    xor esi, esi
    mov rdx, [r12+16]
    mov ecx, [r12+36]
    call .Lmix_queries
    mov [r13+24], rax
    xor eax, eax
    add rsp, 16456
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.La_bad:
    mov eax, 1
    add rsp, 16456
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.La_oom:
    mov eax, 2
    add rsp, 16456
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

# ============================================================================
# 2. uint32_t ba_strided_sweep(const BaStrideIn *in, BaStrideOut *out)
# ============================================================================
.p2align 6
.globl ba_strided_sweep
ba_strided_sweep:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16456
    mov r12, rdi                   # in
    mov r13, rsi                   # out
    test r12, r12
    jz .Lb_bad
    test r13, r13
    jz .Lb_bad

    mov r14d, [r12+16]             # n
    cmp r14d, 1048576
    ja .Lb_bad
    mov eax, [r12+20]              # sweep_count
    cmp eax, 256
    ja .Lb_bad
    test eax, eax
    jz .Lb_chk_qptr
    cmp qword ptr [r12+0], 0
    je .Lb_bad
.Lb_chk_qptr:
    mov ecx, [r12+24]              # query_count
    cmp ecx, 65536
    ja .Lb_bad
    test ecx, ecx
    jz .Lb_chk_init
    cmp qword ptr [r12+8], 0
    je .Lb_bad
.Lb_chk_init:
    cmp dword ptr [r12+28], 2      # init_val <= 2
    ja .Lb_bad

    # Validate all sweeps before allocating or touching *out
    mov rbx, [r12+0]
    mov ecx, [r12+20]
    test ecx, ecx
    jz .Lb_alloc
.p2align 4
.Lb_vs_loop:
    cmp dword ptr [rbx+20], 0      # pad == 0
    jne .Lb_bad
    cmp dword ptr [rbx+12], 2      # val <= 2
    ja .Lb_bad
    cmp dword ptr [rbx+8], 0       # step >= 1
    je .Lb_bad
    mov eax, [rbx+4]               # stop
    cmp eax, r14d                  # stop <= n
    ja .Lb_bad
    cmp dword ptr [rbx+16], r14d   # cond_idx <= n
    ja .Lb_bad
    mov edx, [rbx+0]               # start
    cmp edx, eax
    ja .Lb_vs_next
    test edx, edx
    jz .Lb_bad                     # start >= 1
.Lb_vs_next:
    add rbx, 24
    dec ecx
    jnz .Lb_vs_loop

.Lb_alloc:
    mov qword ptr [rsp+0], 0       # mmap_ptr
    mov qword ptr [rsp+8], 0       # aligned_len
    xor r15d, r15d                 # writes = 0

    test r14d, r14d
    jz .Lb_empty_n
    cmp r14d, 16384
    ja .Lb_do_mmap
    lea rbp, [rsp+64]
    mov edx, [r12+28]              # init_val
    mov rdi, rbp
    mov rsi, r14
    call .Lfill_bytes
    cmp dword ptr [r12+28], 0
    je .Lb_exec
    mov r15, r14                   # writes = n
    jmp .Lb_exec

.Lb_do_mmap:
    lea rdi, [r14+4095]
    and rdi, -4096
    mov [rsp+8], rdi
    call .Ldo_mmap
    test rax, rax
    jz .Lb_oom
    mov [rsp+0], rax
    mov rbp, rax
    mov edx, [r12+28]
    test edx, edx
    jz .Lb_exec                    # already zero-filled by mmap
    mov rdi, rbp
    mov rsi, r14
    call .Lfill_bytes
    mov r15, r14

.Lb_exec:
    mov rbx, [r12+0]               # sweeps
    mov eax, [r12+20]              # sweep_count
    mov [rsp+16], rax
    test eax, eax
    jz .Lb_finish
.p2align 4
.Lb_sw_loop:
    mov ecx, [rbx+16]              # cond_idx
    test ecx, ecx
    jz .Lb_sw_cond_ok
    cmp byte ptr [rbp+rcx-1], 2    # seq[cond_idx] == BA_TRUE?
    jne .Lb_sw_next
.Lb_sw_cond_ok:
    mov eax, [rbx+0]               # start
    mov ecx, [rbx+4]               # stop
    cmp eax, ecx
    ja .Lb_sw_next
    mov r8d, [rbx+8]               # step
    mov r9d, [rbx+12]              # val
    cmp r8d, 1
    jne .Lb_sw_strided
    # Fast step==1 contiguous fill
    sub ecx, eax
    inc rcx                        # len = stop - start + 1
    add r15, rcx
    lea rdi, [rbp+rax-1]
    mov rsi, rcx
    mov edx, r9d
    call .Lfill_bytes
    jmp .Lb_sw_next

.Lb_sw_strided:
    # count = (stop - start) / step + 1
    mov r10d, eax                  # start
    mov eax, ecx
    sub eax, r10d                  # stop - start
    xor edx, edx
    div r8d                        # eax = (stop - start) / step
    inc rax                        # count >= 1
    add r15, rax
    lea rdi, [rbp+r10-1]           # ptr = buf + start - 1
    mov rcx, rax                   # count
    mov r11, r8                    # step64
    cmp rcx, 4
    jb .Lb_sw_tail
.p2align 4
.Lb_sw_u4:
    mov [rdi], r9b
    add rdi, r11
    mov [rdi], r9b
    add rdi, r11
    mov [rdi], r9b
    add rdi, r11
    mov [rdi], r9b
    add rdi, r11
    sub rcx, 4
    cmp rcx, 4
    jae .Lb_sw_u4
.Lb_sw_tail:
    test rcx, rcx
    jz .Lb_sw_next
.p2align 4
.Lb_sw_tloop:
    mov [rdi], r9b
    add rdi, r11
    dec rcx
    jnz .Lb_sw_tloop

.Lb_sw_next:
    add rbx, 24
    dec qword ptr [rsp+16]
    jnz .Lb_sw_loop

.Lb_finish:
    mov rdi, rbp
    mov rsi, r14
    call .Lcount_and_border
    mov [r13+0], rax
    mov [r13+8], rdx
    mov [r13+16], rcx

    mov rdi, rbp
    mov rsi, r14
    mov rdx, [r12+8]
    mov ecx, [r12+24]
    call .Lmix_queries
    mov [r13+24], rax
    mov [r13+32], r15

    mov rdi, [rsp+0]
    mov rsi, [rsp+8]
    call .Ldo_munmap
    xor eax, eax
    add rsp, 16456
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.Lb_empty_n:
    xor eax, eax
    mov [r13+0], rax
    mov [r13+8], rax
    mov [r13+16], rax
    mov [r13+32], rax
    xor edi, edi
    xor esi, esi
    mov rdx, [r12+8]
    mov ecx, [r12+24]
    call .Lmix_queries
    mov [r13+24], rax
    xor eax, eax
    add rsp, 16456
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.Lb_bad:
    mov eax, 1
    add rsp, 16456
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.Lb_oom:
    mov eax, 2
    add rsp, 16456
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

# ============================================================================
# 3. uint32_t ba_dynamic_ops(const BaDynIn *in)
# ============================================================================
.p2align 6
.globl ba_dynamic_ops
ba_dynamic_ops:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    # Stack frame:
    #   [rsp+0..63]:        locals (slab_used, seqs)
    #   [rsp+64..2111]:     16 * 128 B sequence descriptors:
    #                         +0: ptr (u64)
    #                         +8: cap (u32), +12: is_mmap (u32)
    #                         +16: mmap_len (u64)
    #                         +24..111: bins[22] (u32 each)
    #   [rsp+2112..18495]:  16384 B bump stack slab
    # Total sub: 18504 (mod 16 == 8, with 6 pushes + ret = 56 -> aligned!)
    sub rsp, 18504
    test rdi, rdi
    jz .Lc_bad_early
    mov r14d, [rdi+16]             # seqs
    test r14d, r14d
    jz .Lc_bad_early
    cmp r14d, 16
    ja .Lc_bad_early
    mov r15d, [rdi+20]             # count
    cmp r15d, 262144
    ja .Lc_bad_early
    test r15d, r15d
    jz .Lc_ok_early
    mov r12, [rdi+0]               # ops
    mov r13, [rdi+8]               # obs
    test r12, r12
    jz .Lc_bad_early
    test r13, r13
    jz .Lc_bad_early

    # Zero only seqs * 128 B descriptors
    mov [rsp+0], r14               # save seqs
    mov qword ptr [rsp+8], 0       # slab_used = 0
    lea rdi, [rsp+64]
    mov rsi, r14
    shl rsi, 7
    xor edx, edx
    call .Lfill_bytes

    xor ebx, ebx                   # i = 0
.p2align 4
.Lc_op_loop:
    cmp ebx, r15d
    jae .Lc_done_ok
    cmp dword ptr [r12+20], 0      # pad == 0
    jne .Lc_bad_cleanup
    mov eax, [r12+8]               # target
    cmp eax, [rsp+0]               # target < seqs
    jae .Lc_bad_cleanup
    mov ecx, [r12+12]              # action
    cmp ecx, 2
    ja .Lc_bad_cleanup
    shl rax, 7
    lea rbp, [rsp+64+rax]          # desc = &descs[target]

    cmp ecx, 1
    jb .Lc_read
    je .Lc_write
    jmp .Lc_border

# ---- BA_OP_READ (0) ----
.Lc_read:
    cmp dword ptr [r12+16], 0      # val == 0 required
    jne .Lc_bad_cleanup
    mov rax, [r12+0]               # index
    dec rax                        # unsigned (index - 1)
    mov edx, [rbp+8]               # cap
    xor ecx, ecx
    cmp rax, rdx
    jae .Lc_read_store
    mov rdi, [rbp+0]               # ptr
    movzx ecx, byte ptr [rdi+rax]
.Lc_read_store:
    mov [r13+0], rcx
    mov qword ptr [r13+8], 0       # status=0, pad=0
    jmp .Lc_op_next

# ---- BA_OP_WRITE (1) ----
.Lc_write:
    mov edx, [r12+16]              # val
    cmp edx, 2
    ja .Lc_bad_cleanup
    mov rax, [r12+0]               # index
    dec rax
    cmp rax, 2000000               # 1 <= index <= 2000000
    jae .Lc_bad_cleanup
    inc rax                        # idx = index (1..2000000)

    mov ecx, [rbp+8]               # cap
    cmp rax, rcx
    jbe .Lc_write_fits
    # index > cap: if val == BA_ABSENT, no-op!
    test edx, edx
    jz .Lc_write_obs

    # Grow sequence to hold at least idx (rax)
    # new_cap = max(256, cap * 2), doubled until >= idx, capped at 2000000
    mov r8d, ecx
    add r8, r8                     # cap * 2
    cmp r8, 256
    jae .Lc_grow_p2
    mov r8d, 256
.Lc_grow_p2:
    cmp r8, rax
    jae .Lc_grow_cap
    add r8, r8
    jmp .Lc_grow_p2
.Lc_grow_cap:
    mov r9d, 2000000
    cmp r8, r9
    cmova r8, r9                   # new_cap <= 2000000

    # Check if new_cap fits in remaining stack slab (16384 B)
    mov r9, [rsp+8]                # slab_used
    lea r10, [r9+r8]
    cmp r10, 16384
    ja .Lc_grow_mmap

    # Allocate from stack slab
    mov [rsp+8], r10
    lea r11, [rsp+2112+r9]         # new_ptr
    mov [rsp+16], rax              # save idx
    mov [rsp+24], rdx              # save val
    mov [rsp+32], r8               # save new_cap
    mov [rsp+40], r11              # save new_ptr
    # Copy old cap bytes if cap > 0
    mov ecx, [rbp+8]
    test ecx, ecx
    jz .Lc_slab_zero
    mov rsi, [rbp+0]
    mov rdi, r11
    rep movsb
.Lc_slab_zero:
    mov ecx, [rbp+8]
    mov rdi, [rsp+40]
    add rdi, rcx
    mov rsi, [rsp+32]
    sub rsi, rcx
    xor edx, edx
    call .Lfill_bytes
    mov r11, [rsp+40]
    mov r8, [rsp+32]
    mov [rbp+0], r11
    mov [rbp+8], r8d
    mov rax, [rsp+16]
    mov edx, [rsp+24]
    jmp .Lc_write_fits

.Lc_grow_mmap:
    mov [rsp+16], rax              # save idx
    mov [rsp+24], rdx              # save val
    lea rdi, [r8+4095]
    and rdi, -4096                 # aligned_len
    mov [rsp+32], rdi
    call .Ldo_mmap
    test rax, rax
    jz .Lc_oom_cleanup
    mov [rsp+40], rax              # new_ptr
    # Copy old cap bytes into new_ptr (rest is already zero from mmap)
    mov ecx, [rbp+8]
    test ecx, ecx
    jz .Lc_mmap_swap
    mov rsi, [rbp+0]
    mov rdi, rax
    rep movsb
.Lc_mmap_swap:
    # Unmap old buffer if it was mmapped
    cmp dword ptr [rbp+12], 0
    je .Lc_mmap_set
    mov rdi, [rbp+0]
    mov rsi, [rbp+16]
    call .Ldo_munmap
.Lc_mmap_set:
    mov rax, [rsp+40]
    mov rdi, [rsp+32]
    mov [rbp+0], rax
    mov [rbp+16], rdi              # mmap_len = aligned_len
    mov dword ptr [rbp+12], 1      # is_mmap = 1
    mov r8d, 2000000
    cmp rdi, r8
    cmova rdi, r8
    mov [rbp+8], edi               # cap = min(aligned_len, 2000000)
    mov rax, [rsp+16]
    mov edx, [rsp+24]

.Lc_write_fits:
    # rax = idx (1..cap), edx = val (0..2)
    mov rdi, [rbp+0]
    movzx ecx, byte ptr [rdi+rax-1] # old
    mov [rdi+rax-1], dl
    test ecx, ecx
    jz .Lc_w_old_abs
    test edx, edx
    jnz .Lc_write_obs              # present -> present: bins unchanged
    bsr r8, rax
    dec dword ptr [rbp+24+r8*4]    # present -> absent
    jmp .Lc_write_obs
.Lc_w_old_abs:
    test edx, edx
    jz .Lc_write_obs               # absent -> absent: bins unchanged
    bsr r8, rax
    inc dword ptr [rbp+24+r8*4]    # absent -> present
.Lc_write_obs:
    mov qword ptr [r13+0], 0
    mov qword ptr [r13+8], 0
    jmp .Lc_op_next

# ---- BA_OP_BORDER (2) ----
.Lc_border:
    cmp dword ptr [r12+16], 0      # val == 0 required
    jne .Lc_bad_cleanup
    # Compute best_P from desc->bins[0..21]
    mov eax, [rbp+24]              # bin[0]
    add eax, [rbp+28]              # + bin[1]
    add eax, [rbp+32]              # + bin[2] = present in [1, 7]
    xor r10d, r10d                 # best_P = 0
    mov r8d, 8
    cmp eax, 4
    cmova r10, r8                  # if sum > 4: best_P = 8
    mov ecx, 3                     # bin index 3..21 (P = 16 .. 2^22)
    mov r9d, 16                    # P = 16
.p2align 4
.Lc_bin_loop:
    add eax, [rbp+24+rcx*4]
    mov rdx, r9
    shr rdx, 1                     # P / 2
    cmp rax, rdx
    cmova r10, r9
    shl r9, 1
    inc ecx
    cmp ecx, 22
    jb .Lc_bin_loop

    mov rdi, [rbp+0]               # buf
    mov esi, [rbp+8]               # cap
    test r10, r10
    jz .Lc_b_step3_z
    lea rcx, [r10-1]
    cmp rcx, rsi
    ja .Lc_b_bsearch_p
    cmp byte ptr [rdi+rcx-1], 0
    je .Lc_b_bsearch_p
    mov r8, rcx                    # i = best_P - 1
    jmp .Lc_b_step3_go

.Lc_b_bsearch_p:
    xor r8d, r8d                   # lo = 0
    lea r9, [r10-1]                # hi = best_P - 1
    jmp .Lc_b_bsearch

.Lc_b_step3_z:
    xor r8d, r8d                   # i = 0
.Lc_b_step3_go:
    lea r9, [r8+1]                 # j = i + 1
.p2align 4
.Lc_b_exp:
    cmp r9, rsi
    ja .Lc_b_bsearch
    cmp byte ptr [rdi+r9-1], 0
    je .Lc_b_bsearch
    mov r8, r9
    add r9, r9
    jmp .Lc_b_exp

.p2align 4
.Lc_b_bsearch:
    mov rax, r9
    sub rax, r8
    cmp rax, 1
    jbe .Lc_b_done
    shr rax, 1
    add rax, r8
    cmp rax, rsi
    ja .Lc_b_abs
    cmp byte ptr [rdi+rax-1], 0
    je .Lc_b_abs
    mov r8, rax
    jmp .Lc_b_bsearch
.Lc_b_abs:
    mov r9, rax
    jmp .Lc_b_bsearch

.Lc_b_done:
    mov [r13+0], r8
    mov qword ptr [r13+8], 0

.Lc_op_next:
    add r12, 24
    add r13, 16
    inc ebx
    jmp .Lc_op_loop

.Lc_done_ok:
    xor r15d, r15d                 # status = BA_OK (0)
    jmp .Lc_cleanup
.Lc_bad_cleanup:
    mov r15d, 1                    # status = BA_BAD_ARGS (1)
    jmp .Lc_cleanup
.Lc_oom_cleanup:
    mov r15d, 2                    # status = BA_OOM (2)

.Lc_cleanup:
    xor ebx, ebx
    mov r14, [rsp+0]               # seqs
.Lc_cl_loop:
    cmp rbx, r14
    jae .Lc_cl_done
    mov rax, rbx
    shl rax, 7
    lea rbp, [rsp+64+rax]
    cmp dword ptr [rbp+12], 0
    je .Lc_cl_next
    mov rdi, [rbp+0]
    mov rsi, [rbp+16]
    call .Ldo_munmap
.Lc_cl_next:
    inc rbx
    jmp .Lc_cl_loop
.Lc_cl_done:
    mov eax, r15d
    add rsp, 18504
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.Lc_ok_early:
    xor eax, eax
    add rsp, 18504
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.Lc_bad_early:
    mov eax, 1
    add rsp, 18504
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

# ============================================================================
# 4. uint32_t ba_round_churn(const BaChurnIn *in, BaChurnOut *out)
# ============================================================================
.p2align 6
.globl ba_round_churn
ba_round_churn:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    # Stack frame:
    #   [rsp+0..127]:     locals
    #   [rsp+128..16511]: 16384 B stack slab
    # Total sub: 16520 (mod 16 == 8, with 6 pushes + ret = 56 -> aligned!)
    sub rsp, 16520
    mov r12, rdi                   # in
    mov r13, rsi                   # out
    test r12, r12
    jz .Ld_bad
    test r13, r13
    jz .Ld_bad

    cmp dword ptr [r12+20], 0      # pad == 0
    jne .Ld_bad
    test dword ptr [r12+16], -8    # (flags & ~7) == 0
    jnz .Ld_bad
    mov eax, [r12+0]               # rounds
    cmp eax, 2048
    ja .Ld_bad
    mov ecx, [r12+4]               # max_n
    cmp ecx, 262144
    ja .Ld_bad
    mov edx, [r12+8]               # strides
    test edx, edx
    jz .Ld_bad
    cmp edx, 16
    ja .Ld_bad
    mov r8, rax
    imul r8, rcx                   # (u64)rounds * max_n
    cmp r8, 4194304
    ja .Ld_bad

    # Valid args: zero *out
    xor r8d, r8d
    mov [r13+0], r8
    mov [r13+8], r8
    mov [r13+16], r8
    mov [r13+24], r8
    mov [r13+32], r8

    test eax, eax
    jz .Ld_ok_ret
    test ecx, ecx
    jz .Ld_ok_ret

    mov qword ptr [rsp+0], 0       # mmap_ptr
    mov qword ptr [rsp+8], 0       # aligned_len
    mov qword ptr [rsp+16], 0      # digest
    mov qword ptr [rsp+24], 0      # border_sum
    mov qword ptr [rsp+32], 0      # true_sum
    mov qword ptr [rsp+40], 0      # false_sum
    mov qword ptr [rsp+48], 0      # completed_rounds

    cmp ecx, 16384
    ja .Ld_do_mmap
    lea rbp, [rsp+128]             # buf = stack slab
    jmp .Ld_loop_start

.Ld_do_mmap:
    lea rdi, [rcx+4095]
    and rdi, -4096
    mov [rsp+8], rdi
    call .Ldo_mmap
    test rax, rax
    jz .Ld_oom_ret
    mov [rsp+0], rax
    mov rbp, rax

.Ld_loop_start:
    mov r14d, 1                    # r = 1
.p2align 4
.Ld_round_loop:
    cmp r14d, [r12+0]              # r <= rounds
    ja .Ld_done

    # 1. Determine n_r -> r15
    mov r15d, [r12+4]              # max_n
    test dword ptr [r12+16], 1     # BA_CHURN_VARY_SIZE
    jz .Ld_nr_ready
    cmp r15d, 4
    jb .Ld_nr_ready
    mov r8d, r15d
    shr r8d, 2                     # lo = max_n / 4
    mov r9d, r15d
    sub r9d, r8d
    inc r9                         # span = max_n - lo + 1
    mov rax, r14
    imul rax, 997
    mov ecx, [r12+12]              # seed
    add rax, rcx
    xor edx, edx
    div r9                         # rdx = (r * 997 + seed) % span
    lea r15, [r8+rdx]              # n_r

.Ld_nr_ready:
    # 2. Fill 1..n_r with init_r = ((r ^ seed) & 1) ? 2 : 1
    mov eax, r14d
    xor eax, [r12+12]
    and eax, 1
    inc eax                        # 1 (FALSE) or 2 (TRUE)
    mov rdi, rbp
    mov rsi, r15
    mov edx, eax
    call .Lfill_bytes

    # 3. For k = 1 .. strides
    mov ebx, 1                     # k = 1
    mov r8d, [r12+8]               # strides
.p2align 4
.Ld_k_loop:
    cmp ebx, r8d
    ja .Ld_clear_holes
    lea r9d, [rbx+1]               # step = k + 1
    mov eax, r9d                   # start = step (if k odd)
    mov edx, 1                     # v = BA_FALSE (if k odd)
    test ebx, 1
    jnz .Ld_k_odd
    add eax, eax                   # start = step * 2 (if k even)
    mov edx, 2                     # v = BA_TRUE (if k even)
.Ld_k_odd:
    cmp rax, r15
    ja .Ld_k_next
    # Strided overwrite: idx = start .. n_r step r9
    lea rdi, [rbp+rax-1]
    mov rcx, r15
    sub rcx, rax
    mov rax, rcx
    xor ecx, ecx
    # count = (n_r - start) / step + 1
    push rdx
    xor edx, edx
    div r9
    pop rdx
    inc rax                        # count
    cmp rax, 4
    jb .Ld_k_tail
.p2align 4
.Ld_k_u4:
    mov [rdi], dl
    add rdi, r9
    mov [rdi], dl
    add rdi, r9
    mov [rdi], dl
    add rdi, r9
    mov [rdi], dl
    add rdi, r9
    sub rax, 4
    cmp rax, 4
    jae .Ld_k_u4
.Ld_k_tail:
    test rax, rax
    jz .Ld_k_next
.p2align 4
.Ld_k_tloop:
    mov [rdi], dl
    add rdi, r9
    dec rax
    jnz .Ld_k_tloop
.Ld_k_next:
    inc ebx
    jmp .Ld_k_loop

.Ld_clear_holes:
    # 4. If (flags & 2) && n_r >= 8: drop = (r % 5) + 1; clear n_r - drop + 1 .. n_r
    test dword ptr [r12+16], 2
    jz .Ld_metrics
    cmp r15, 8
    jb .Ld_metrics
    mov eax, r14d
    xor edx, edx
    mov ecx, 5
    div ecx                        # edx = r % 5
    inc edx                        # drop = 1..5
    mov rcx, r15
    sub rcx, rdx                   # 0-based start = n_r - drop
    lea rdi, [rbp+rcx]
.Ld_clr_loop:
    mov byte ptr [rdi], 0
    inc rdi
    dec edx
    jnz .Ld_clr_loop

.Ld_metrics:
    # 5. Compute border (rax), true_count (rdx), false_count (rcx)
    mov rdi, rbp
    mov rsi, r15
    call .Lcount_and_border
    add [rsp+24], rax              # border_sum += b
    add [rsp+32], rdx              # true_sum += t_cnt
    add [rsp+40], rcx              # false_sum += f_cnt
    inc qword ptr [rsp+48]         # completed_rounds++

    # Spot states: s1=state(1), s2=state(n_r/2), s3=state(n_r-1), s4=state(n_r)
    movzx r8d, byte ptr [rbp+0]    # s1 (n_r >= 1)
    xor r9d, r9d                   # s2 = 0
    xor r10d, r10d                 # s3 = 0
    cmp r15, 2
    jb .Ld_s4
    mov rdi, r15
    shr rdi, 1
    movzx r9d, byte ptr [rbp+rdi-1] # s2
    movzx r10d, byte ptr [rbp+r15-2] # s3
.Ld_s4:
    movzx r11d, byte ptr [rbp+r15-1] # s4
    shl r9d, 2
    shl r10d, 4
    shl r11d, 6
    or r8d, r9d
    or r8d, r10d
    or r8d, r11d                   # pack

    # 6. Fold b (rax), t_cnt (rdx), f_cnt (rcx), pack (r8) into digest
    mov r9, 0x9e3779b185ebca87
    mov r10, 0x517cc1b727220a95
    mov r11, [rsp+16]              # digest
    xor r11, rax
    imul r11, r9
    add r11, r10
    xor r11, rdx
    imul r11, r9
    add r11, r10
    xor r11, rcx
    imul r11, r9
    add r11, r10
    xor r11, r8
    imul r11, r9
    add r11, r10
    mov [rsp+16], r11

    # 7. If (flags & 4) && r == 1: transient 256 KiB mmap probe
    cmp r14d, 1
    jne .Ld_round_next
    test dword ptr [r12+16], 4
    jz .Ld_round_next
    mov edi, 262144
    call .Ldo_mmap
    test rax, rax
    jz .Ld_oom_cleanup
    mov rdi, rax
    mov esi, 262144
    call .Ldo_munmap

.Ld_round_next:
    inc r14d
    jmp .Ld_round_loop

.Ld_done:
    mov rdi, [rsp+0]
    mov rsi, [rsp+8]
    call .Ldo_munmap
    mov rax, [rsp+16]
    mov [r13+0], rax
    mov rax, [rsp+24]
    mov [r13+8], rax
    mov rax, [rsp+32]
    mov [r13+16], rax
    mov rax, [rsp+40]
    mov [r13+24], rax
    mov rax, [rsp+48]
    mov [r13+32], rax
.Ld_ok_ret:
    xor eax, eax
    add rsp, 16520
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.Ld_oom_cleanup:
    mov rdi, [rsp+0]
    mov rsi, [rsp+8]
    call .Ldo_munmap
    xor eax, eax
    mov [r13+0], rax
    mov [r13+8], rax
    mov [r13+16], rax
    mov [r13+24], rax
    mov [r13+32], rax
.Ld_oom_ret:
    mov eax, 2
    add rsp, 16520
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.Ld_bad:
    mov eax, 1
    add rsp, 16520
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.section .note.GNU-stack,"",@progbits
