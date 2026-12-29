# Standalone whole-process adapter for call-closure-v1.
# Links with sealed startup.S, print.S, number.S, a descriptor steps.S
# (containing schedule metadata only: kind, rounds/mode, flags/0), and entry.o.
# Reads runtime workload arguments from argv, invokes closure_dispatch or
# closure_recurse, and formats the exact Lua-equivalent output via run_print.
.intel_syntax noprefix
.text
.globl cli_start
.type cli_start, @function
cli_start:
    mov rdi, [rsp]
    lea rsi, [rsp+8]
    lea rdx, [rip+.Lwrite]
    call validate_argv
    test eax, eax
    jnz .Lexit

    mov rbp, rsp
    sub rsp, 768
    and rsp, -16

    mov rax, [rip+steps]            # kind: 0 = dispatch, 1 = recurse
    test rax, rax
    jnz .Lrecurse

    # Dispatch: expect argc == 6 (prog, steps, m, seed, factor, probe)
    cmp qword ptr [rbp], 6
    jne .Lbad

    mov rdi, [rbp+16]               # argv[1] = steps
    call .Lparse_int
    mov [rsp], rax                  # in.steps

    mov rdi, [rbp+24]               # argv[2] = m
    call .Lparse_int
    mov [rsp+8], rax                # in.m

    mov rdi, [rbp+32]               # argv[3] = seed
    call .Lparse_int
    mov [rsp+16], rax               # in.seed

    mov rdi, [rbp+40]               # argv[4] = factor
    call .Lparse_f64
    movsd [rsp+24], xmm0            # in.factor

    mov rdi, [rbp+48]               # argv[5] = probe
    call .Lparse_int
    mov [rsp+32], rax               # in.probe

    mov rax, [rip+steps+8]          # rounds
    mov [rsp+40], eax
    mov rax, [rip+steps+16]         # flags
    mov [rsp+44], eax

    mov rdi, rsp                    # &in (48 bytes)
    lea rsi, [rsp+48]               # &out (72 bytes at [rsp+48..119])
    call closure_dispatch
    test eax, eax
    jnz .Lbad

    # Zero events area [rsp+256..767] (64 qwords)
    lea rdi, [rsp+256]
    xor eax, eax
    mov ecx, 64
    rep stosq

    # Line 1: sum_acc (0), sum_limit (0), total_hits (0), sum_scale (1), end (6)
    lea r14, [rsp+256]
    mov rax, [rsp+48]               # sum_acc
    mov [r14+8], rax
    mov rax, [rsp+56]               # sum_limit
    mov [r14+32], rax
    mov rax, [rsp+64]               # total_hits
    mov [r14+56], rax
    mov qword ptr [r14+72], 1       # kind = binary64
    mov rax, [rsp+72]               # sum_scale bits
    mov [r14+80], rax
    mov qword ptr [r14+96], 6       # end print

    # Line 2: probe
    cmp byte ptr [rsp+112], 0       # probe_present?
    je .Lprobe_false

    mov rax, [rsp+80]               # probe_acc
    mov [r14+128], rax
    mov qword ptr [r14+144], 1      # kind = binary64
    mov rax, [rsp+88]               # probe_scale bits
    mov [r14+152], rax
    mov rax, [rsp+96]               # probe_hits
    mov [r14+176], rax
    mov qword ptr [r14+192], 6      # end print
    mov r15d, 9
    jmp .Lprint

.Lprobe_false:
    mov qword ptr [r14+120], 4      # kind = false
    mov qword ptr [r14+144], 6      # end print
    mov r15d, 7
    jmp .Lprint

.Lrecurse:
    # Recurse: expect argc == 5 (prog, tail_steps, n, seed, factor)
    cmp qword ptr [rbp], 5
    jne .Lbad

    mov rdi, [rbp+16]               # argv[1] = tail_steps
    call .Lparse_int
    mov [rsp], rax                  # in.tail_steps

    mov rdi, [rbp+24]               # argv[2] = n
    call .Lparse_int
    mov [rsp+8], rax                # in.n

    mov rdi, [rbp+32]               # argv[3] = seed
    call .Lparse_int
    mov [rsp+16], rax               # in.seed

    mov rdi, [rbp+40]               # argv[4] = factor
    call .Lparse_f64
    movsd [rsp+24], xmm0            # in.factor

    mov rax, [rip+steps+8]          # mode
    mov [rsp+32], eax
    mov dword ptr [rsp+36], 0       # pad = 0

    mov rdi, rsp                    # &in (40 bytes)
    lea rsi, [rsp+48]               # &out (48 bytes at [rsp+48..95])
    call closure_recurse
    test eax, eax
    jnz .Lbad

    lea rdi, [rsp+256]
    xor eax, eax
    mov ecx, 64
    rep stosq

    # Line 1: tail_sum (0), tail_peak (0), tail_scale (1), tree_sum (0), tree_peak (0), tree_scale (1), end (6)
    lea r14, [rsp+256]
    mov rax, [rsp+48]               # tail_sum
    mov [r14+8], rax
    mov rax, [rsp+56]               # tail_peak
    mov [r14+32], rax
    mov qword ptr [r14+48], 1       # kind = binary64
    mov rax, [rsp+64]               # tail_scale
    mov [r14+56], rax
    mov rax, [rsp+72]               # tree_sum
    mov [r14+80], rax
    mov rax, [rsp+80]               # tree_peak
    mov [r14+104], rax
    mov qword ptr [r14+120], 1      # kind = binary64
    mov rax, [rsp+88]               # tree_scale
    mov [r14+128], rax
    mov qword ptr [r14+144], 6      # end print
    mov r15d, 7

.Lprint:
    mov eax, 16
    mov edi, 1
    mov esi, 0x5401
    lea rdx, [rsp+128]
    syscall
    xor edx, edx
    test eax, eax
    sete dl
    lea rdi, [rsp+256]
    mov rsi, r15
    lea rcx, [rip+.Lwrite]
    call run_print
.Lexit:
    mov edi, eax
    mov eax, 60
    syscall
    ud2
.Lbad:
    mov eax, 125
    jmp .Lexit

.Lparse_int:
    xor esi, esi
.Lpi_len:
    cmp byte ptr [rdi+rsi], 0
    je .Lpi_call
    inc rsi
    jmp .Lpi_len
.Lpi_call:
    xor edx, edx
    call parse_number
    cmp edx, 1
    jne .Lbad
    ret

.Lparse_f64:
    xor esi, esi
.Lpf_len:
    cmp byte ptr [rdi+rsi], 0
    je .Lpf_call
    inc rsi
    jmp .Lpf_len
.Lpf_call:
    xor edx, edx
    call parse_number
    cmp edx, 2
    je .Lpf_bits
    cmp edx, 1
    jne .Lbad
    cvtsi2sd xmm0, rax
    ret
.Lpf_bits:
    movq xmm0, rax
    ret

.Lwrite:
    mov eax, 1
    syscall
    ret
.section .note.GNU-stack,"",@progbits
