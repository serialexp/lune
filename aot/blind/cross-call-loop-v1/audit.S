# Trusted same-process audit adapter verifying ZERO memory syscalls and flat RSS across repeated calls.
.intel_syntax noprefix
.text
.globl _start
_start:
    cmp qword ptr [rsp], 2
    jne .Lfail
    mov rax, [rsp + 16]
    movzx ebp, byte ptr [rax]
    sub rsp, 4608
    and rsp, -16
    # Pre-touch our frame + 32 KiB candidate stack so smaps_rollup snapshots isolate any leak
    lea rax, [rsp + 4096]
    mov ecx, 10
.Lwarm:
    mov byte ptr [rax], 0
    sub rax, 4096
    loop .Lwarm

    # Initialize and pre-touch all static BSS buffers (including dst buffers)
    lea rbx, [rip + .Lbuf_i1]
    lea r12, [rip + .Lbuf_i2]
    lea r8,  [rip + .Lbuf_i3]
    lea r13, [rip + .Lbuf_f1]
    lea r14, [rip + .Lbuf_f2]
    lea r9,  [rip + .Lbuf_f3]
    xor ecx, ecx
.Linit:
    mov [rbx + rcx * 8], rcx
    mov rax, rcx
    or rax, 1
    mov [r12 + rcx * 8], rax
    mov qword ptr [r8 + rcx * 8], 0
    cvtsi2sd xmm0, rcx
    vmovsd [r13 + rcx * 8], xmm0
    vmovsd [r14 + rcx * 8], xmm0
    mov qword ptr [r9 + rcx * 8], 0
    inc ecx
    cmp ecx, 16384
    jb .Linit

    lea rbx, [rip + .Lbuf_rec]
    xor ecx, ecx
.Linit_rec:
    mov [rbx], rcx
    mov [rbx + 8], rcx
    cvtsi2sd xmm0, rcx
    vmovsd [rbx + 16], xmm0
    mov eax, ecx
    and eax, 3
    mov [rbx + 24], eax
    mov eax, ecx
    and eax, 1
    mov [rbx + 28], eax
    add rbx, 32
    inc ecx
    cmp ecx, 4096
    jb .Linit_rec

    call .Lsample                   # baseline smaps_rollup snapshot
    mov r15d, 32                    # 32 repeated calls
    cmp bpl, 'i'
    je .Lrun_int
    cmp bpl, 'f'
    je .Lrun_fp
    cmp bpl, 'c'
    je .Lrun_call
    cmp bpl, 'k'
    je .Lrun_cb
    jmp .Lfail

.Lrun_int:
    lea rax, [rip + .Lbuf_i1]
    mov [rsp], rax                  # src
    lea rax, [rip + .Lbuf_i2]
    mov [rsp + 8], rax              # aux
    lea rax, [rip + .Lbuf_i3]
    mov [rsp + 16], rax             # dst
    mov qword ptr [rsp + 24], 13
    mov qword ptr [rsp + 32], 7
    mov qword ptr [rsp + 40], 17
    mov qword ptr [rsp + 48], -500
    mov qword ptr [rsp + 56], 500
    mov qword ptr [rsp + 64], 1
    mov dword ptr [rsp + 72], 16384
    mov dword ptr [rsp + 76], 2
    mov dword ptr [rsp + 80], 0     # affine
    mov dword ptr [rsp + 84], 0
.Lri_loop:
    mov rdi, rsp
    lea rsi, [rsp + 128]
    call loop_int_pipeline
    test eax, eax
    jnz .Lfail
    call .Lsample
    dec r15d
    jnz .Lri_loop
    jmp .Ldone

.Lrun_fp:
    lea rax, [rip + .Lbuf_f1]
    mov [rsp], rax
    lea rax, [rip + .Lbuf_f2]
    mov [rsp + 8], rax
    mov [rsp + 16], rax
    lea rax, [rip + .Lbuf_f3]
    mov [rsp + 24], rax
    mov rax, 0x3ff4000000000000     # 1.25
    mov [rsp + 32], rax
    mov rax, 0x3fe0000000000000     # 0.5
    mov [rsp + 40], rax
    mov rax, 0xc059000000000000     # -100.0
    mov [rsp + 48], rax
    mov rax, 0x4059000000000000     # 100.0
    mov [rsp + 56], rax
    mov qword ptr [rsp + 64], 0
    mov dword ptr [rsp + 72], 16384
    mov dword ptr [rsp + 76], 2
    mov dword ptr [rsp + 80], 0
    mov dword ptr [rsp + 84], 0
.Lrf_loop:
    mov rdi, rsp
    lea rsi, [rsp + 128]
    call loop_fp_blend
    test eax, eax
    jnz .Lfail
    call .Lsample
    dec r15d
    jnz .Lrf_loop
    jmp .Ldone

.Lrun_call:
    xor r12d, r12d                  # mode = 0 (pure_hoist)
    jmp .Lrc_setup
.Lrun_cb:
    mov r12d, 2                     # mode = 2 (callback)
.Lrc_setup:
    mov qword ptr [rsp + 160], 3    # scale
    mov qword ptr [rsp + 168], 5    # bias
    mov qword ptr [rsp + 176], 7    # divisor
    mov qword ptr [rsp + 184], -1000
    mov qword ptr [rsp + 192], 1000
    mov rax, 0x3fe0000000000000     # 0.5
    mov [rsp + 200], rax
    mov qword ptr [rsp + 224], 0    # state.acc
    mov qword ptr [rsp + 232], 0
    mov qword ptr [rsp + 240], 0
    mov qword ptr [rsp + 248], 0
    lea rax, [rip + .Lbuf_rec]
    mov [rsp], rax
    lea rax, [rsp + 160]
    mov [rsp + 8], rax
    lea rax, [rsp + 224]
    mov [rsp + 16], rax
    xor eax, eax
    cmp r12d, 2
    jne 1f
    lea rax, [rip + .Laudit_cb]
1:  mov [rsp + 24], rax
    mov dword ptr [rsp + 32], 4096
    mov dword ptr [rsp + 36], 2
    mov [rsp + 40], r12d
    mov dword ptr [rsp + 44], 0
.Lrc_loop:
    mov rdi, rsp
    lea rsi, [rsp + 128]
    call loop_cross_call
    test eax, eax
    jnz .Lfail
    call .Lsample
    dec r15d
    jnz .Lrc_loop

.Ldone:
    lea rdi, [rip + .Lstatus_path]
    call .Ldump_file
    xor edi, edi
    mov eax, 231
    syscall

.Lfail:
    mov edi, 1
    mov eax, 231
    syscall

.p2align 4
.Laudit_cb:
    mov rax, [rdi + 8]
    add rax, [rsi + 8]
    mov [rdi + 8], rax
    add [rdx], rax
    inc qword ptr [rdx + 24]
    xor eax, eax
    ret

.Lsample:
    lea rdi, [rip + .Lsmaps_path]
.Ldump_file:
    mov rsi, rdi
    mov edi, -100
    xor edx, edx                    # O_RDONLY
    xor r10d, r10d
    mov eax, 257                    # openat
    syscall
    test rax, rax
    js .Lfail
    mov r14, rax
.Ldf_loop:
    mov rdi, r14
    lea rsi, [rsp + 512]
    mov edx, 3584
    xor eax, eax                    # read
    syscall
    test rax, rax
    js .Lfail
    jz .Ldf_close
    mov rdx, rax
    mov edi, 1
    mov eax, 1                      # write
    syscall
    cmp rax, rdx
    jne .Lfail
    jmp .Ldf_loop
.Ldf_close:
    mov rdi, r14
    mov eax, 3                      # close
    syscall
    ret

.section .rodata
.Lsmaps_path:
    .asciz "/proc/self/smaps_rollup"
.Lstatus_path:
    .asciz "/proc/self/status"

.bss
.align 32
.Lbuf_i1: .space 16384 * 8
.Lbuf_i2: .space 16384 * 8
.Lbuf_i3: .space 16384 * 8
.Lbuf_f1: .space 16384 * 8
.Lbuf_f2: .space 16384 * 8
.Lbuf_f3: .space 16384 * 8
.Lbuf_rec: .space 4096 * 32

.section .note.GNU-stack,"",@progbits
