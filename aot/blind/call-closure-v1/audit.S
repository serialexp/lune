.intel_syntax noprefix
.section .rodata
.Lsmaps: .asciz "/proc/self/smaps_rollup"
.Lhalf:  .quad 0x3fe0000000000000
.text
.globl _start
_start:
    sub rsp, 4352
    and rsp, -16
    mov byte ptr [rsp], 0
    mov byte ptr [rsp+4095], 0
    call .Lsample                   # baseline anonymous KiB
    mov r12d, 16
.Lloop:
    # closure_dispatch(steps=65536, m=65536, seed=12345, factor=0.5, probe=32768, rounds=2, flags=0)
    mov qword ptr [rsp], 65536
    mov qword ptr [rsp+8], 65536
    mov qword ptr [rsp+16], 12345
    mov rax, [rip+.Lhalf]
    mov [rsp+24], rax
    mov qword ptr [rsp+32], 32768
    mov dword ptr [rsp+40], 2
    mov dword ptr [rsp+44], 0
    mov rdi, rsp
    lea rsi, [rsp+48]
    call closure_dispatch
    test eax, eax
    jnz .Lfail
    call .Lsample
    dec r12d
    jnz .Lloop

    # closure_recurse(tail_steps=131072, n=65536, seed=12345, factor=0.5, mode=1)
    mov qword ptr [rsp], 131072
    mov qword ptr [rsp+8], 65536
    mov qword ptr [rsp+16], 12345
    mov rax, [rip+.Lhalf]
    mov [rsp+24], rax
    mov dword ptr [rsp+32], 1
    mov dword ptr [rsp+36], 0
    mov rdi, rsp
    lea rsi, [rsp+48]
    call closure_recurse
    test eax, eax
    jnz .Lfail
    call .Lsample

    xor edi, edi
    mov eax, 60
    syscall
.Lfail:
    mov edi, 1
    mov eax, 60
    syscall
.Lsample:
    mov eax, 257                    # openat
    mov edi, -100
    lea rsi, [rip+.Lsmaps]
    xor edx, edx
    syscall
    test rax, rax
    js .Lfail
    mov r13, rax
    xor eax, eax                    # read
    mov rdi, r13
    lea rsi, [rsp+256]
    mov edx, 4000
    syscall
    test rax, rax
    jle .Lfail
    mov rdx, rax
    mov eax, 1                      # write to stdout
    mov edi, 1
    lea rsi, [rsp+256]
    syscall
    cmp rax, rdx
    jne .Lfail
    mov eax, 3                      # close
    mov rdi, r13
    syscall
    ret
.section .note.GNU-stack,"",@progbits
