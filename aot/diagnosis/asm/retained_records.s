.equ DEFAULT_N, 0
.equ MAX_N, 16777216
.equ OUTPUTS, 1
.include "process.inc"
solve:
    xor eax, eax
    test r12, r12
    jz .Ldone
    # Contiguous unboxed AoS: {i64 sequence, i64 weight, i64 balance} (24 B/row).
    # Two distinct passes: Loop 1 allocates and populates all n retained records;
    # Loop 2 traverses them from memory to accumulate the checksum.
    lea rsi, [r12+r12*2]
    shl rsi, 3
    allocate
    mov r13, rax
    mov rdi, rax
    mov ecx, 1
    mov edx, 1
    mov r8d, 3
    xor r9d, r9d
.Lfill:
    mov [rdi], rcx
    mov [rdi+8], rdx
    mov [rdi+16], r8
    add rdi, 24
    inc rdx
    cmp edx, 17
    cmove edx, r9d
    add r8, 2
    inc rcx
    cmp rcx, r12
    jbe .Lfill
    xor eax, eax
    mov rsi, r13
.Lsum:
    mov rcx, [rsi]
    mov rdx, [rsi+8]
    imul rdx, [rsi+16]
    add rax, rcx
    add rax, rdx
    add rsi, 24
    cmp rsi, rdi
    jb .Lsum
.Ldone:
    ret
