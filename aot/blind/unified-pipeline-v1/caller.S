# Trusted freestanding whole-process adapter for unified-pipeline-v1.
# Reads 80-byte Header + payload on stdin, invokes exported entry point,
# writes 56-byte result (+ optional observations for kind=1, full=1).
.intel_syntax noprefix
.text
.globl _start, cli_start
_start:
cli_start:
    mov rbx, rsp
    sub rsp, 4608
    and rsp, -16
    # Stack frame:
    #   [rsp+0..79]:     Header (80 B: kind, w[0..6], f[0..5])
    #   [rsp+80..135]:   Output record (56 B = 7 * u64)
    #   [rsp+144..239]:  Call input struct (up to 88 B)
    #   [rsp+240..295]:  Call output struct (up to 48 B)
    #   [rsp+304]:       out_fd (u32)
    #   [rsp+320..4415]: inline scratch (4096 B)
    xor r14d, r14d                 # caller mmap_ptr = 0
    xor r15d, r15d                 # caller mmap_len = 0
    mov dword ptr [rsp+304], 1     # default stdout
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
    mov [rsp+304], eax

.Lread_hdr:
    mov rsi, rsp
    mov edx, 80
    call .Lread_all
    # Zero output record [rsp+80..135]
    xor eax, eax
    mov [rsp+80], rax
    mov [rsp+88], rax
    mov [rsp+96], rax
    mov [rsp+104], rax
    mov [rsp+112], rax
    mov [rsp+120], rax
    mov [rsp+128], rax

    mov eax, [rsp]                 # kind
    cmp eax, 4
    ja .Lbad
    je .Lk_composed
    cmp eax, 1
    jb .Lk_rec
    je .Lk_tbl
    cmp eax, 2
    je .Lk_arr
    jmp .Lk_num

# ---- kind 0: up_record_store ----
.Lk_rec:
    mov ebp, [rsp+4]               # count
    cmp ebp, 262144
    ja .Lbad
    mov r12, rbp
    shl r12, 5                     # bytes = count * 32
    lea r13, [rsp+320]
    cmp r12, 4096
    jbe .Lk_rec_read
    mov rdi, r12
    call .Lcaller_mmap
    mov r13, rax
.Lk_rec_read:
    mov rsi, r13
    mov rdx, r12
    call .Lread_all
    mov [rsp+144], r13             # ops
    test ebp, ebp
    jnz .Lk_rec_set
    mov qword ptr [rsp+144], 0
.Lk_rec_set:
    mov [rsp+152], ebp             # count
    mov eax, [rsp+8]
    mov [rsp+156], eax             # max_recs
    mov eax, [rsp+12]
    mov [rsp+160], eax             # cells
    mov eax, [rsp+16]
    mov [rsp+164], eax             # rounds
    lea rdi, [rsp+144]
    lea rsi, [rsp+240]
    call up_record_store
    mov eax, eax
    mov [rsp+80], rax
    mov rax, [rsp+240]
    mov [rsp+88], rax              # present_hash
    mov rax, [rsp+248]
    mov [rsp+96], rax              # absent_count
    mov rax, [rsp+256]
    mov [rsp+104], rax             # alias_hits
    mov rax, [rsp+264]
    mov [rsp+112], rax             # cell_digest
    mov eax, [rsp+272]
    mov [rsp+120], rax             # live_recs
    mov eax, [rsp+276]
    mov [rsp+128], rax             # completed
    jmp .Lwrite_out

# ---- kind 1: up_table_sparse ----
.Lk_tbl:
    mov ebp, [rsp+8]               # count
    cmp ebp, 262144
    ja .Lbad
    mov r12, rbp
    shl r12, 6                     # 64 B per op (40 ops + 24 obs)
    lea r13, [rsp+320]
    cmp r12, 4096
    jbe .Lk_tbl_read
    mov rdi, r12
    call .Lcaller_mmap
    mov r13, rax
.Lk_tbl_read:
    imul rbx, rbp, 40              # ops bytes
    mov rsi, r13
    mov rdx, rbx
    call .Lread_all
    lea r12, [r13+rbx]             # obs ptr
    mov [rsp+144], r13
    mov [rsp+152], r12
    test ebp, ebp
    jnz .Lk_tbl_go
    mov qword ptr [rsp+144], 0
    mov qword ptr [rsp+152], 0
.Lk_tbl_go:
    mov [rsp+160], ebp             # count
    mov eax, [rsp+4]
    mov [rsp+164], eax             # tables
    lea rdi, [rsp+144]
    call up_table_sparse
    mov eax, eax
    mov [rsp+80], rax
    mov [rsp+104], rbp             # count
    xor eax, eax                   # dlo
    xor edx, edx                   # dhi
    cmp qword ptr [rsp+80], 0
    jne .Lk_tbl_save
    movabs r8, 0x9e3779b185ebca87
    mov rsi, r12
    mov ecx, ebp
.Lk_tbl_dig:
    test ecx, ecx
    jz .Lk_tbl_save
    mov r9, [rsi]
    mov r10, [rsi+8]
    mov r11, [rsi+16]
    xor rax, r9
    imul rax, r8
    mov rdi, r10
    shl rdi, 4
    add rdi, r10
    add rax, rdi
    add rax, r11
    add rdx, r9
    imul rdx, rdx, 33
    shl r10, 16
    or r10, r11
    xor rdx, r10
    add rsi, 24
    dec ecx
    jmp .Lk_tbl_dig
.Lk_tbl_save:
    mov [rsp+88], rax
    mov [rsp+96], rdx
    lea rsi, [rsp+80]
    mov edx, 56
    call .Lwrite_all
    cmp dword ptr [rsp+12], 1      # full?
    jne .Lok
    cmp qword ptr [rsp+80], 0
    jne .Lok
    mov rsi, r12
    imul rdx, rbp, 24
    call .Lwrite_all
    jmp .Lok

# ---- kind 2: up_array_stencil ----
.Lk_arr:
    mov ebp, [rsp+4]               # n
    cmp ebp, 262144
    ja .Lbad
    mov ebx, [rsp+20]              # init_len
    mov ecx, [rsp+16]              # alias_kind
    # pool_len = (alias_kind == 0) ? 2*n : init_len (keep in r12 across mmap!)
    mov r12d, ebx
    test ecx, ecx
    jnz .Lk_arr_pl
    lea r12d, [ebp+ebp]
.Lk_arr_pl:
    lea r9, [r12+rbp]
    shl r9, 3                      # total bytes = (pool_len + n) * 8
    lea r13, [rsp+320]
    cmp r9, 4096
    jbe .Lk_arr_read
    mov rdi, r9
    call .Lcaller_mmap
    mov r13, rax
.Lk_arr_read:
    # Read init_len doubles into pool (r13), then n doubles into aux (r13 + pool_len*8)
    shl r12, 3
    add r12, r13                   # aux ptr
    test ebp, ebp
    jz .Lk_arr_call
    mov rsi, r13
    mov rdx, rbx
    shl rdx, 3
    call .Lread_all
    mov rsi, r12
    mov rdx, rbp
    shl rdx, 3
    call .Lread_all
.Lk_arr_call:
    mov ecx, [rsp+16]              # alias_kind
    mov rax, r13                   # src
    mov rdx, r13                   # dst
    cmp ecx, 4
    jne .Lk_arr_s_ok
    add rax, 8
.Lk_arr_s_ok:
    test ecx, ecx
    jnz .Lk_arr_d1
    lea rdx, [r13+rbp*8]
    jmp .Lk_arr_d_ok
.Lk_arr_d1:
    cmp ecx, 2
    jne .Lk_arr_d3
    add rdx, 8
    jmp .Lk_arr_d_ok
.Lk_arr_d3:
    cmp ecx, 3
    jne .Lk_arr_d_ok
    add rdx, 24
.Lk_arr_d_ok:
    test ebp, ebp
    jnz .Lk_arr_fill_in
    xor eax, eax
    xor edx, edx
    xor r12d, r12d
.Lk_arr_fill_in:
    mov [rsp+144], rax             # src
    mov [rsp+152], r12             # aux
    mov [rsp+160], rdx             # dst
    mov [rsp+168], ebp             # n
    mov eax, [rsp+8]
    mov [rsp+172], eax             # passes
    mov eax, [rsp+12]
    mov [rsp+176], eax             # mode
    mov dword ptr [rsp+180], 0     # pad
    # Copy 6 doubles from Header.f [rsp+32..79] to UpArrayIn [rsp+184..231]
    mov rax, [rsp+32]
    mov [rsp+184], rax
    mov rax, [rsp+40]
    mov [rsp+192], rax
    mov rax, [rsp+48]
    mov [rsp+200], rax
    mov rax, [rsp+56]
    mov [rsp+208], rax
    mov rax, [rsp+64]
    mov [rsp+216], rax
    mov rax, [rsp+72]
    mov [rsp+224], rax
    lea rdi, [rsp+144]
    lea rsi, [rsp+240]
    call up_array_stencil
    mov eax, eax
    mov [rsp+80], rax
    mov rax, [rsp+240]
    mov [rsp+88], rax              # ordered_acc bits
    mov rax, [rsp+248]
    mov [rsp+96], rax              # bit_sum
    mov rax, [rsp+256]
    mov [rsp+104], rax             # bit_xor
    mov rax, [rsp+264]
    mov [rsp+112], rax             # count
    jmp .Lwrite_out

# ---- kind 3: up_numeric_edges ----
.Lk_num:
    mov ebp, [rsp+4]               # n
    cmp ebp, 65536
    ja .Lbad
    mov ebx, [rsp+8]               # mode
    cmp ebx, 2
    ja .Lbad
    # Allocate 5 * n * 8 bytes (xs, ys/ia, ib, dst_f, dst_i)
    imul r12, rbp, 40
    lea r13, [rsp+320]
    cmp r12, 4096
    jbe .Lk_num_read
    mov rdi, r12
    call .Lcaller_mmap
    mov r13, rax
.Lk_num_read:
    mov r12, rbp
    shl r12, 3                     # stride = n * 8 (r12 survives .Lread_all)
    test ebp, ebp
    jz .Lk_num_zero
    cmp ebx, 2
    je .Lk_num_r2
    # mode 0/1: read xs (n*8) + ys (n*8)
    mov rsi, r13
    lea rdx, [r12+r12]
    call .Lread_all
    mov [rsp+144], r13             # xs
    lea rax, [r13+r12]
    mov [rsp+152], rax             # ys
    mov qword ptr [rsp+160], 0     # ia
    mov qword ptr [rsp+168], 0     # ib
    lea rax, [r13+r12*2]
    mov [rsp+176], rax             # dst_f
    mov qword ptr [rsp+184], 0     # dst_i
    jmp .Lk_num_go
.Lk_num_r2:
    # mode 2: read xs, ia, ib (3 * n * 8)
    mov rsi, r13
    lea rdx, [r12+r12*2]
    call .Lread_all
    mov [rsp+144], r13             # xs
    mov qword ptr [rsp+152], 0     # ys
    lea rax, [r13+r12]
    mov [rsp+160], rax             # ia
    lea rax, [r13+r12*2]
    mov [rsp+168], rax             # ib
    lea rax, [r13+r12*2]
    add rax, r12
    mov [rsp+176], rax             # dst_f
    add rax, r12
    mov [rsp+184], rax             # dst_i
    jmp .Lk_num_go
.Lk_num_zero:
    xor eax, eax
    mov [rsp+144], rax
    mov [rsp+152], rax
    mov [rsp+160], rax
    mov [rsp+168], rax
    mov [rsp+176], rax
    mov [rsp+184], rax
.Lk_num_go:
    mov [rsp+192], ebp             # n
    mov [rsp+196], ebx             # mode
    lea rdi, [rsp+144]
    lea rsi, [rsp+240]
    call up_numeric_edges
    mov eax, eax
    mov [rsp+80], rax
    mov rax, [rsp+240]
    mov [rsp+88], rax              # hash_f
    mov rax, [rsp+248]
    mov [rsp+96], rax              # hash_i
    mov rax, [rsp+256]
    mov [rsp+104], rax             # exact_int_count
    mov eax, [rsp+264]
    mov [rsp+112], rax             # completed
    jmp .Lwrite_out

# ---- kind 4: up_composed_session ----
.Lk_composed:
    lea rdi, [rsp+4]               # UpComposedIn lives directly at hdr.w[0..5]!
    lea rsi, [rsp+240]
    call up_composed_session
    mov eax, eax
    mov [rsp+80], rax
    mov rax, [rsp+240]
    mov [rsp+88], rax
    mov rax, [rsp+248]
    mov [rsp+96], rax
    mov rax, [rsp+256]
    mov [rsp+104], rax
    mov rax, [rsp+264]
    mov [rsp+112], rax
    mov rax, [rsp+272]
    mov [rsp+120], rax
    mov rax, [rsp+280]
    mov [rsp+128], rax

.Lwrite_out:
    lea rsi, [rsp+80]
    mov edx, 56
    call .Lwrite_all
.Lok:
    xor ebx, ebx
    jmp .Lexit
.Lbad:
    mov ebx, 2
.Lexit:
    test r14, r14
    jz .Lexit_now
    mov rdi, r14
    mov rsi, r15
    mov eax, 11
    syscall
.Lexit_now:
    mov edi, ebx
    mov eax, 60
    syscall

.Lcaller_mmap:
    add rdi, 4095
    and rdi, -4096
    mov r15, rdi
    mov rsi, rdi
    xor edi, edi
    mov edx, 3
    mov r10d, 0x22
    mov r8, -1
    xor r9d, r9d
    mov eax, 9
    syscall
    cmp rax, -4095
    jae .Lbad
    mov r14, rax
    ret

.Lread_all:
    xor edi, edi
    xor r8d, r8d
    jmp .Lio
.Lwrite_all:
    mov edi, [rsp+312]             # [rsp+304] + 8 bytes return addr!
    mov r8d, 1
.Lio:
    test rdx, rdx
    jz .Lio_done
    mov eax, r8d
    syscall
    cmp rax, -4                    # EINTR
    je .Lio
    test rax, rax
    jle .Lbad
    add rsi, rax
    sub rdx, rax
    jmp .Lio
.Lio_done:
    ret
.section .note.GNU-stack,"",@progbits
