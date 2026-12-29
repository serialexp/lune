# Standalone whole-process adapter for record-shape-v1.
# Static .rodata steps: {kind (0=retained, 1=churn), passes_or_mode, flags_or_0}.
# Runtime arguments:
#   retained: argv[1]=n, argv[2]=seed, argv[3]=factor, argv[4]=probe
#   churn:    argv[1]=n, argv[2]=seed, argv[3]=factor
.intel_syntax noprefix
.text
.globl cli_start
cli_start:
    mov rdi, [rsp]
    lea rsi, [rsp+8]
    lea rdx, [rip+.Lwrite]
    call validate_argv
    test eax, eax
    jnz .Lexit

    mov rbp, rsp
    sub rsp, 768                    # [rsp..rsp+127] in/out structs, [rsp+128..255] ioctl, [rsp+256..767] events

    cmp qword ptr [rip+steps], 0
    jne .Lchurn

    # Retained: expect argc == 5
    cmp qword ptr [rbp], 5
    jne .Lbad

    mov rdi, [rbp+16]               # argv[1] = n
    call .Lparse_int
    mov [rsp], rax                  # in.n

    mov rdi, [rbp+24]               # argv[2] = seed
    call .Lparse_int
    mov [rsp+8], rax                # in.seed

    mov rdi, [rbp+32]               # argv[3] = factor
    call .Lparse_f64
    movsd [rsp+16], xmm0            # in.factor

    mov rdi, [rbp+40]               # argv[4] = probe
    call .Lparse_int
    mov [rsp+24], rax               # in.probe

    mov rax, [rip+steps+8]          # passes
    mov [rsp+32], eax
    mov rax, [rip+steps+16]         # flags
    mov [rsp+36], eax

    mov rdi, rsp                    # &in
    lea rsi, [rsp+40]               # &out (88 bytes at [rsp+40..127])
    call record_retained
    test eax, eax
    jnz .Lbad

    # Zero events area [rsp+256..767] (64 qwords)
    lea rdi, [rsp+256]
    xor eax, eax
    mov ecx, 64
    rep stosq

    # Build Line 1 events (6 values + end_print = 7 events, 24 bytes each)
    lea r14, [rsp+256]
    mov rax, [rsp+40]               # sum_id
    mov [r14+8], rax
    mov rax, [rsp+48]               # sum_weight
    mov [r14+32], rax
    mov rax, [rsp+56]               # sum_bonus
    mov [r14+56], rax
    mov rax, [rsp+64]               # bonus_count
    mov [r14+80], rax
    mov rax, [rsp+72]               # active_count
    mov [r14+104], rax
    mov qword ptr [r14+120], 1      # kind = binary64
    mov rax, [rsp+80]               # sum_scale bits
    mov [r14+128], rax
    mov qword ptr [r14+144], 6      # end print

    # Build Line 2 events (probe)
    cmp byte ptr [rsp+120], 0       # probe_present?
    je .Lprobe_false

    # probe_id (0), probe_weight (0), probe_scale (1), probe_active (4/5), probe_bonus (0/3), end (6)
    mov rax, [rsp+88]               # probe_id
    mov [r14+176], rax
    mov rax, [rsp+96]               # probe_weight
    mov [r14+200], rax
    mov qword ptr [r14+216], 1      # kind = binary64
    mov rax, [rsp+104]              # probe_scale bits
    mov [r14+224], rax
    movzx eax, byte ptr [rsp+121]   # probe_active (0/1)
    add eax, 4                      # 4 = false, 5 = true
    mov [r14+240], rax
    cmp byte ptr [rsp+122], 0       # probe_bonus_present?
    je .Lprobe_bonus_nil
    mov rax, [rsp+112]              # probe_bonus
    mov [r14+272], rax
    jmp .Lprobe_end
.Lprobe_bonus_nil:
    mov qword ptr [r14+264], 3      # kind = nil
.Lprobe_end:
    mov qword ptr [r14+288], 6      # end print
    mov r15d, 13
    jmp .Lprint

.Lprobe_false:
    mov qword ptr [r14+168], 4      # kind = false
    mov qword ptr [r14+192], 6      # end print
    mov r15d, 9
    jmp .Lprint

.Lchurn:
    # Churn: expect argc == 4
    cmp qword ptr [rbp], 4
    jne .Lbad

    mov rdi, [rbp+16]               # argv[1] = n
    call .Lparse_int
    mov [rsp], rax                  # in.n

    mov rdi, [rbp+24]               # argv[2] = seed
    call .Lparse_int
    mov [rsp+8], rax                # in.seed

    mov rdi, [rbp+32]               # argv[3] = factor
    call .Lparse_f64
    movsd [rsp+16], xmm0            # in.factor

    mov rax, [rip+steps+8]          # mode
    mov [rsp+24], eax
    mov dword ptr [rsp+28], 0

    mov rdi, rsp                    # &in (32 bytes)
    lea rsi, [rsp+32]               # &out (40 bytes at [rsp+32..71])
    call record_churn
    test eax, eax
    jnz .Lbad

    lea rdi, [rsp+256]
    xor eax, eax
    mov ecx, 64
    rep stosq

    lea r14, [rsp+256]
    mov rax, [rsp+32]               # sum_int
    mov [r14+8], rax
    mov rax, [rsp+40]               # bonus_count
    mov [r14+32], rax
    mov rax, [rsp+48]               # active_count
    mov [r14+56], rax
    mov qword ptr [r14+72], 1       # kind = binary64
    mov rax, [rsp+56]               # sum_scale
    mov [r14+80], rax
    mov qword ptr [r14+96], 1       # kind = binary64
    mov rax, [rsp+64]               # last_scale
    mov [r14+104], rax
    mov qword ptr [r14+120], 6      # end print
    mov r15d, 6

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

# Parse signed integer from NUL-terminated string in rdi -> rax.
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

# Parse binary64 (or int promoted to binary64) from NUL-terminated string in rdi -> xmm0.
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
