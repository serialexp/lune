# Trusted same-process audit adapter for unified-pipeline-v1:
# verifies flat anonymous RSS, zero leaked mappings, zero syscalls on small/pure
# paths, and clean unwind on injected ENOMEM and error paths.
.intel_syntax noprefix
.text
.globl _start
_start:
    cmp qword ptr [rsp], 2
    jne .Lfail
    mov rax, [rsp+16]
    movzx ebp, byte ptr [rax]
    sub rsp, 4608
    and rsp, -16
    # Pre-touch stack buffer [rsp+4096] down through 36 KiB below rsp before sample 1
    lea rax, [rsp+4096]
    mov ecx, 11
.Lwarm:
    mov byte ptr [rax], 0
    sub rax, 4096
    loop .Lwarm

    cmp bpl, 'a'
    je .Lm_rec_small
    cmp bpl, 'b'
    je .Lm_rec_lo
    cmp bpl, 'c'
    je .Lm_rec_hi
    cmp bpl, 'd'
    je .Lm_tbl_churn
    cmp bpl, 'e'
    je .Lm_tbl_oom
    cmp bpl, 'f'
    je .Lm_arr
    cmp bpl, 'g'
    je .Lm_num
    cmp bpl, 'h'
    je .Lm_cmp_lo
    cmp bpl, 'i'
    je .Lm_cmp_hi
    cmp bpl, 'j'
    je .Lm_cmp_depth
    cmp bpl, 'k'
    je .Lm_cmp_keyerr
    cmp bpl, 'l'
    je .Lm_cmp_oom
    jmp .Lfail

.Lm_rec_small:
    # 64 records, 16 rounds -> fits on stack (0 maps)
    lea rbx, [rip+.Lrec_ops]
    xor ecx, ecx
.Lm_rs_fill:
    mov dword ptr [rbx], 0
    mov [rbx+4], ecx
    mov dword ptr [rbx+8], 0xffff
    mov dword ptr [rbx+12], 0
    mov [rbx+16], rcx
    mov qword ptr [rbx+24], 0
    add rbx, 32
    inc ecx
    cmp ecx, 64
    jb .Lm_rs_fill
    call .Lsample
    lea rax, [rip+.Lrec_ops]
    mov [rsp], rax
    mov dword ptr [rsp+8], 64
    mov dword ptr [rsp+12], 64
    mov dword ptr [rsp+16], 4
    mov dword ptr [rsp+20], 16
    mov rdi, rsp
    lea rsi, [rsp+64]
    call up_record_store
    test eax, eax
    jnz .Lfail
    call .Lsample
    jmp .Ldone

.Lm_rec_lo:
    mov r12d, 1
    jmp .Lm_rec_big
.Lm_rec_hi:
    mov r12d, 8
.Lm_rec_big:
    lea rbx, [rip+.Lrec_ops]
    xor ecx, ecx
.Lm_rb_fill:
    mov dword ptr [rbx], 0
    mov [rbx+4], ecx
    mov dword ptr [rbx+8], 0x5555
    mov dword ptr [rbx+12], 0
    mov [rbx+16], rcx
    mov qword ptr [rbx+24], 0
    add rbx, 32
    inc ecx
    cmp ecx, 4096
    jb .Lm_rb_fill
    call .Lsample
    lea rax, [rip+.Lrec_ops]
    mov [rsp], rax
    mov dword ptr [rsp+8], 4096
    mov dword ptr [rsp+12], 4096
    mov dword ptr [rsp+16], 8
    mov [rsp+20], r12d
    mov rdi, rsp
    lea rsi, [rsp+64]
    call up_record_store
    test eax, eax
    jnz .Lfail
    call .Lsample
    jmp .Ldone

.Lm_tbl_churn:
    # 128 waves of 32 inserts + 32 deletes on small live set -> 0 maps!
    lea rbx, [rip+.Ltbl_ops]
    xor r12d, r12d                 # wave
.Lm_tc_w:
    xor ecx, ecx
.Lm_tc_ins:
    mov eax, r12d
    shl eax, 6
    add eax, ecx
    inc eax
    mov dword ptr [rbx], 0
    mov dword ptr [rbx+4], 1
    mov [rbx+8], rax
    mov qword ptr [rbx+16], 1
    mov [rbx+24], rax
    mov qword ptr [rbx+32], 1
    add rbx, 40
    inc ecx
    cmp ecx, 32
    jb .Lm_tc_ins
    xor ecx, ecx
.Lm_tc_del:
    mov eax, r12d
    shl eax, 6
    add eax, ecx
    inc eax
    mov dword ptr [rbx], 0
    mov dword ptr [rbx+4], 1
    mov [rbx+8], rax
    mov qword ptr [rbx+16], 1
    mov qword ptr [rbx+24], 0
    mov qword ptr [rbx+32], 0
    add rbx, 40
    inc ecx
    cmp ecx, 32
    jb .Lm_tc_del
    inc r12d
    cmp r12d, 128
    jb .Lm_tc_w
    # Pre-touch .Ltbl_obs pages before sample 1
    lea rax, [rip+.Ltbl_obs]
    mov ecx, 48
.Lm_tc_touch:
    mov byte ptr [rax], 0
    add rax, 4096
    loop .Lm_tc_touch
    call .Lsample
    lea rax, [rip+.Ltbl_ops]
    mov [rsp], rax
    lea rax, [rip+.Ltbl_obs]
    mov [rsp+8], rax
    mov dword ptr [rsp+16], 8192
    mov dword ptr [rsp+20], 1
    mov rdi, rsp
    call up_table_sparse
    test eax, eax
    jnz .Lfail
    call .Lsample
    jmp .Ldone

.Lm_tbl_oom:
    # 4096 unique inserts with ENOMEM injected on 2nd mmap -> must return UP_OOM (2) & preserve prefix!
    lea rbx, [rip+.Ltbl_ops]
    lea r14, [rip+.Ltbl_obs]
    xor ecx, ecx
.Lm_to_fill:
    mov dword ptr [rbx], 0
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
    cmp ecx, 4096
    jb .Lm_to_fill
    call .Lsample
    lea rax, [rip+.Ltbl_ops]
    mov [rsp], rax
    lea rbx, [rip+.Ltbl_obs]
    mov [rsp+8], rbx
    mov dword ptr [rsp+16], 4096
    mov dword ptr [rsp+20], 1
    mov rdi, rsp
    call up_table_sparse
    cmp eax, 2                     # UP_OOM
    jne .Lfail
    # First entry must be completed (status==0), last untouched (status==-1)
    cmp qword ptr [rbx+16], 0
    jne .Lfail
    cmp qword ptr [r14-8], -1
    jne .Lfail
    call .Lsample
    jmp .Ldone

.Lm_arr:
    lea rax, [rip+.Ldbl_a]
    mov ecx, 24
.Lm_arr_touch:
    mov byte ptr [rax], 0
    add rax, 4096
    loop .Lm_arr_touch
    call .Lsample
    lea rax, [rip+.Ldbl_a]
    mov [rsp], rax
    lea rax, [rip+.Ldbl_b]
    mov [rsp+8], rax
    lea rax, [rip+.Ldbl_c]
    mov [rsp+16], rax
    mov dword ptr [rsp+24], 4096
    mov dword ptr [rsp+28], 2
    mov dword ptr [rsp+32], 0
    mov dword ptr [rsp+36], 0
    mov rax, 0x3ff0000000000000
    mov [rsp+40], rax
    mov [rsp+48], rax
    mov qword ptr [rsp+56], 0
    mov rax, 0xc0c0000000000000
    mov [rsp+64], rax
    mov rax, 0x40c0000000000000
    mov [rsp+72], rax
    mov qword ptr [rsp+80], 0
    mov rdi, rsp
    lea rsi, [rsp+96]
    call up_array_stencil
    test eax, eax
    jnz .Lfail
    call .Lsample
    jmp .Ldone

.Lm_num:
    lea rax, [rip+.Ldbl_a]
    mov ecx, 24
.Lm_num_touch:
    mov byte ptr [rax], 0
    add rax, 4096
    loop .Lm_num_touch
    call .Lsample
    lea rax, [rip+.Ldbl_a]
    mov [rsp], rax
    lea rax, [rip+.Ldbl_b]
    mov [rsp+8], rax
    mov qword ptr [rsp+16], 0
    mov qword ptr [rsp+24], 0
    lea rax, [rip+.Ldbl_c]
    mov [rsp+32], rax
    mov qword ptr [rsp+40], 0
    mov dword ptr [rsp+48], 1024
    mov dword ptr [rsp+52], 0
    mov rdi, rsp
    lea rsi, [rsp+96]
    call up_numeric_edges
    test eax, eax
    jnz .Lfail
    call .Lsample
    jmp .Ldone

.Lm_cmp_lo:
    mov dword ptr [rsp], 1
    jmp .Lm_cmp_run
.Lm_cmp_hi:
    mov dword ptr [rsp], 32
.Lm_cmp_run:
    mov dword ptr [rsp+4], 512
    mov dword ptr [rsp+8], 64
    mov dword ptr [rsp+12], 32
    mov dword ptr [rsp+16], 12345
    mov dword ptr [rsp+20], 0
    mov r15d, 0
    mov r12d, 1
    jmp .Lm_cmp_exec

.Lm_cmp_depth:
    mov dword ptr [rsp], 4
    mov dword ptr [rsp+4], 256
    mov dword ptr [rsp+8], 128
    mov dword ptr [rsp+12], 129
    mov dword ptr [rsp+16], 12345
    mov dword ptr [rsp+20], 0
    mov r15d, 6                    # UP_DEPTH_LIMIT
    mov r12d, 1
    jmp .Lm_cmp_exec

.Lm_cmp_keyerr:
    mov dword ptr [rsp], 4
    mov dword ptr [rsp+4], 256
    mov dword ptr [rsp+8], 64
    mov dword ptr [rsp+12], 16
    mov dword ptr [rsp+16], 12345
    mov dword ptr [rsp+20], 1
    mov r15d, 3                    # UP_KEY_NIL
    mov r12d, 16
    jmp .Lm_cmp_exec

.Lm_cmp_oom:
    mov dword ptr [rsp], 4
    mov dword ptr [rsp+4], 256
    mov dword ptr [rsp+8], 64
    mov dword ptr [rsp+12], 16
    mov dword ptr [rsp+16], 12345
    mov dword ptr [rsp+20], 3      # transient 256 KiB mmap -> 2nd mmap hits ENOMEM!
    mov r15d, 2                    # UP_OOM
    mov r12d, 1

.Lm_cmp_exec:
    call .Lsample
.Lm_cmp_again:
    mov rdi, rsp
    lea rsi, [rsp+64]
    mov qword ptr [rsp+64], -1
    mov qword ptr [rsp+72], -1
    mov qword ptr [rsp+80], -1
    mov qword ptr [rsp+88], -1
    mov qword ptr [rsp+96], -1
    mov qword ptr [rsp+104], -1
    call up_composed_session
    cmp eax, r15d
    jne .Lfail
    test eax, eax
    jz .Lm_cmp_samp
    mov rax, [rsp+64]
    or rax, [rsp+72]
    or rax, [rsp+80]
    or rax, [rsp+88]
    or rax, [rsp+96]
    or rax, [rsp+104]
    jnz .Lfail
.Lm_cmp_samp:
    call .Lsample
    dec r12d
    jnz .Lm_cmp_again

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
.Lrec_ops: .skip 4096 * 32
.Ltbl_ops: .skip 8192 * 40
.Ltbl_obs: .skip 8192 * 24
.Ldbl_a:   .skip 4096 * 8
.Ldbl_b:   .skip 4096 * 8
.Ldbl_c:   .skip 4096 * 8
.section .note.GNU-stack,"",@progbits
