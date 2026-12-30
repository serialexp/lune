# Trusted freestanding whole-process adapter for bool-array-v1.
# Reads 32-byte Header + payload on stdin, invokes exported entry point,
# writes 48-byte result (+ optional BaDynObs[] for kind=2, full=1).
.intel_syntax noprefix
.text
.globl _start, cli_start
_start:
cli_start:
    mov rbx, rsp
    sub rsp, 4480
    and rsp, -16
    # Stack frame:
    #   [rsp+0..31]:     Header (32 B: kind, w[0..6])
    #   [rsp+32..79]:    Output record (48 B = 6 * u64; [rsp+40..79] = 40 B out struct)
    #   [rsp+80..127]:   Call input struct (up to 40 B)
    #   [rsp+128]:       out_fd (u32)
    #   [rsp+136..199]:  scratch locals
    #   [rsp+256..4351]: inline scratch (4096 B)
    xor r14d, r14d                 # caller mmap_ptr = 0
    xor r15d, r15d                 # caller mmap_len = 0
    mov dword ptr [rsp+128], 1     # default stdout
    cmp qword ptr [rbx], 1
    je .Lread_hdr
    cmp qword ptr [rbx], 2
    jne .Lbad
    mov rsi, [rbx+16]
    mov edi, -100
    mov edx, 193                   # O_WRONLY | O_CREAT | O_EXCL
    mov r10d, 384                  # 0600
    mov eax, 257
    syscall
    test rax, rax
    js .Lbad
    mov [rsp+128], eax

.Lread_hdr:
    mov rsi, rsp
    mov edx, 32
    call .Lread_all
    # Zero output record [rsp+32..79]
    xor eax, eax
    mov [rsp+32], rax
    mov [rsp+40], rax
    mov [rsp+48], rax
    mov [rsp+56], rax
    mov [rsp+64], rax
    mov [rsp+72], rax

    mov eax, [rsp]                 # kind
    cmp eax, 3
    ja .Lbad
    je .Lk_churn
    cmp eax, 1
    jb .Lk_bulk
    je .Lk_stride
    jmp .Lk_dyn

# ---- kind 0: ba_bulk_fill ----
.Lk_bulk:
    mov eax, [rsp+4]               # n
    mov r8d, [rsp+8]               # fill_count
    mov r9d, [rsp+12]              # patch_count
    mov r10d, [rsp+16]             # query_count
    cmp r8d, 32
    ja .Lbad
    cmp r9d, 1024
    ja .Lbad
    cmp r10d, 65536
    ja .Lbad
    mov [rsp+136], rax             # save n
    mov [rsp+144], r8              # fill_count
    mov [rsp+152], r9              # patch_count
    mov [rsp+160], r10             # query_count

    mov r12, r8
    shl r12, 4                     # fill_bytes = fill_count * 16
    mov rcx, r9
    shl rcx, 4                     # patch_bytes = patch_count * 16
    mov rdx, r10
    shl rdx, 3                     # query_bytes = query_count * 8
    mov [rsp+168], r12
    mov [rsp+176], rcx
    add r12, rcx
    add r12, rdx                   # total payload bytes

    lea r13, [rsp+256]
    cmp r12, 4096
    jbe .Lk_bulk_read
    mov rdi, r12
    call .Lcaller_mmap
    mov r13, rax
.Lk_bulk_read:
    mov rsi, r13
    mov rdx, r12
    call .Lread_all

    # Build BaBulkIn at [rsp+80..119]
    xor eax, eax
    mov r8, [rsp+144]              # fill_count
    mov rcx, r13
    test r8, r8
    cmovz rcx, rax
    mov [rsp+80], rcx              # fills

    mov r9, [rsp+152]              # patch_count
    mov rcx, r13
    add rcx, [rsp+168]
    test r9, r9
    cmovz rcx, rax
    mov [rsp+88], rcx              # patches

    mov r10, [rsp+160]             # query_count
    mov rcx, r13
    add rcx, [rsp+168]
    add rcx, [rsp+176]
    test r10, r10
    cmovz rcx, rax
    mov [rsp+96], rcx              # queries

    mov eax, [rsp+136]
    mov [rsp+104], eax             # n
    mov [rsp+108], r8d             # fill_count
    mov [rsp+112], r9d             # patch_count
    mov [rsp+116], r10d            # query_count

    lea rdi, [rsp+80]
    lea rsi, [rsp+40]
    call ba_bulk_fill
    mov [rsp+32], rax
    jmp .Lwrite_out

# ---- kind 1: ba_strided_sweep ----
.Lk_stride:
    mov eax, [rsp+4]               # n
    mov r8d, [rsp+8]               # sweep_count
    mov r9d, [rsp+12]              # query_count
    mov r10d, [rsp+16]             # init_val
    cmp r8d, 256
    ja .Lbad
    cmp r9d, 65536
    ja .Lbad
    mov [rsp+136], rax             # n
    mov [rsp+144], r8              # sweep_count
    mov [rsp+152], r9              # query_count
    mov [rsp+160], r10             # init_val

    mov r12, r8
    imul r12, 24                   # sweep_bytes = sweep_count * 24
    mov [rsp+168], r12
    mov rcx, r9
    shl rcx, 3                     # query_bytes = query_count * 8
    add r12, rcx                   # total payload bytes

    lea r13, [rsp+256]
    cmp r12, 4096
    jbe .Lk_stride_read
    mov rdi, r12
    call .Lcaller_mmap
    mov r13, rax
.Lk_stride_read:
    mov rsi, r13
    mov rdx, r12
    call .Lread_all

    # Build BaStrideIn at [rsp+80..111]
    xor eax, eax
    mov r8, [rsp+144]
    mov rcx, r13
    test r8, r8
    cmovz rcx, rax
    mov [rsp+80], rcx              # sweeps

    mov r9, [rsp+152]
    mov rcx, r13
    add rcx, [rsp+168]
    test r9, r9
    cmovz rcx, rax
    mov [rsp+88], rcx              # queries

    mov eax, [rsp+136]
    mov [rsp+96], eax              # n
    mov [rsp+100], r8d             # sweep_count
    mov [rsp+104], r9d             # query_count
    mov eax, [rsp+160]
    mov [rsp+108], eax             # init_val

    lea rdi, [rsp+80]
    lea rsi, [rsp+40]
    call ba_strided_sweep
    mov [rsp+32], rax
    jmp .Lwrite_out

# ---- kind 2: ba_dynamic_ops ----
.Lk_dyn:
    mov r8d, [rsp+4]               # seqs
    mov ebp, [rsp+8]               # count
    cmp ebp, 262144
    ja .Lbad
    mov [rsp+136], r8              # seqs
    mov r12, rbp
    imul r12, 24                   # ops_bytes = count * 24
    mov rcx, rbp
    shl rcx, 4                     # obs_bytes = count * 16
    mov [rsp+144], r12             # ops_bytes
    mov [rsp+152], rcx             # obs_bytes
    lea rax, [r12+rcx]             # total_bytes
    lea r13, [rsp+256]
    cmp rax, 4096
    jbe .Lk_dyn_read
    mov rdi, rax
    call .Lcaller_mmap
    mov r13, rax
.Lk_dyn_read:
    mov rsi, r13
    mov rdx, [rsp+144]
    call .Lread_all

    # Build BaDynIn at [rsp+80..103]
    xor eax, eax
    mov rcx, r13
    test ebp, ebp
    cmovz rcx, rax
    mov [rsp+80], rcx              # ops
    mov rdx, r13
    add rdx, [rsp+144]             # obs = r13 + ops_bytes
    mov [rsp+160], rdx
    test ebp, ebp
    cmovz rdx, rax
    mov [rsp+88], rdx              # obs
    mov eax, [rsp+136]
    mov [rsp+96], eax              # seqs
    mov [rsp+100], ebp             # count

    lea rdi, [rsp+80]
    call ba_dynamic_ops
    mov [rsp+32], rax
    test eax, eax
    jnz .Lk_dyn_emit

    # Fold digest over ops[0..count-1] and obs[0..count-1]
    xor r8d, r8d                   # value_digest
    xor r9d, r9d                   # status_digest
    xor r10d, r10d                 # border_last
    xor r11d, r11d                 # read_true
    xor rbx, rbx                   # read_false
    mov rsi, r13                   # ops ptr
    mov rdi, [rsp+160]             # obs ptr
    mov rcx, rbp                   # count
    test rcx, rcx
    jz .Lk_dyn_store
    mov rax, 0x9e3779b185ebca87
    mov rdx, 0x517cc1b727220a95
    mov [rsp+168], rax
    mov [rsp+176], rdx
.Lk_dyn_fold:
    mov rax, [rdi+0]               # obs.value
    xor r8, rax
    imul r8, [rsp+168]
    add r8, [rsp+176]

    mov eax, [rdi+8]               # obs.status
    xor r9, rax
    imul r9, [rsp+168]
    add r9, [rsp+176]

    mov eax, [rsi+12]              # op.action
    cmp eax, 2
    jne .Lk_dyn_chk_read
    mov r10, [rdi+0]
    jmp .Lk_dyn_next
.Lk_dyn_chk_read:
    test eax, eax
    jnz .Lk_dyn_next
    mov rax, [rdi+0]
    cmp rax, 2
    jne .Lk_dyn_chk_f
    inc r11
    jmp .Lk_dyn_next
.Lk_dyn_chk_f:
    cmp rax, 1
    jne .Lk_dyn_next
    inc rbx
.Lk_dyn_next:
    add rsi, 24
    add rdi, 16
    dec rcx
    jnz .Lk_dyn_fold

.Lk_dyn_store:
    mov [rsp+40], r8
    mov [rsp+48], r9
    mov [rsp+56], r10
    mov [rsp+64], r11
    mov [rsp+72], rbx

.Lk_dyn_emit:
    lea rsi, [rsp+32]
    mov edx, 48
    call .Lwrite_all
    cmp dword ptr [rsp+12], 0      # full != 0?
    je .Lexit_ok
    mov rdx, [rsp+152]             # obs_bytes
    test rdx, rdx
    jz .Lexit_ok
    mov rsi, [rsp+160]
    call .Lwrite_all
    jmp .Lexit_ok

# ---- kind 3: ba_round_churn ----
.Lk_churn:
    mov eax, [rsp+4]
    mov [rsp+80], eax              # rounds
    mov eax, [rsp+8]
    mov [rsp+84], eax              # max_n
    mov eax, [rsp+12]
    mov [rsp+88], eax              # strides
    mov eax, [rsp+16]
    mov [rsp+92], eax              # seed
    mov eax, [rsp+20]
    mov [rsp+96], eax              # flags
    mov dword ptr [rsp+100], 0     # pad = 0
    lea rdi, [rsp+80]
    lea rsi, [rsp+40]
    call ba_round_churn
    mov [rsp+32], rax

.Lwrite_out:
    lea rsi, [rsp+32]
    mov edx, 48
    call .Lwrite_all

.Lexit_ok:
    test r14, r14
    jz .Lexit_zero
    mov rdi, r14
    mov rsi, r15
    mov eax, 11
    syscall
.Lexit_zero:
    xor edi, edi
    mov eax, 60
    syscall

.Lbad:
    mov edi, 2
    mov eax, 60
    syscall

.Lcaller_mmap:
    add rdi, 4095
    and rdi, -4096
    mov rsi, rdi
    xor edi, edi
    mov edx, 3
    mov r10d, 34
    mov r8, -1
    xor r9d, r9d
    mov eax, 9
    syscall
    cmp rax, -4095
    jae .Lbad
    mov r14, rax
    mov r15, rsi
    ret

.Lread_all:
    test rdx, rdx
    jz .Lra_done
.Lra_loop:
    xor eax, eax
    xor edi, edi
    syscall
    test rax, rax
    jle .Lbad
    add rsi, rax
    sub rdx, rax
    jnz .Lra_loop
.Lra_done:
    ret

.Lwrite_all:
    test rdx, rdx
    jz .Lwa_done
.Lwa_loop:
    mov eax, 1
    mov edi, [rsp+136]             # out_fd (+8 for return address)
    syscall
    test rax, rax
    jle .Lbad
    add rsi, rax
    sub rdx, rax
    jnz .Lwa_loop
.Lwa_done:
    ret

.section .note.GNU-stack,"",@progbits
