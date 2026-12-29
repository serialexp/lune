# Trusted whole-process adapter. Input is a fixed wire header plus optional
# TableOp records on stdin. Output is a fixed result plus optional observations.
.intel_syntax noprefix
.text
.globl _start, cli_start
_start:
cli_start:
    mov rbx, rsp
    sub rsp, 4224
    and rsp, -16
    xor r14d, r14d               # optional caller-owned input/output mapping
    mov dword ptr [rsp+96], 1
    cmp qword ptr [rbx], 1
    je .Lread_header
    cmp qword ptr [rbx], 2
    jne .Lbad
    mov rsi, [rbx+16]            # untimed exact transcript may target a file
    mov edi, -100
    mov edx, 193                 # O_WRONLY | O_CREAT | O_EXCL
    mov r10d, 384                # 0600
    mov eax, 257
    syscall
    test rax, rax
    js .Lbad
    mov [rsp+96], eax
.Lread_header:
    mov rsi, rsp
    mov edx, 32
    call .Lread_all
    cmp dword ptr [rsp], 1
    je .Llife
    cmp dword ptr [rsp], 0
    jne .Lbad
    mov ebp, [rsp+8]
    cmp ebp, 524288
    ja .Lbad
    lea r12, [rsp+128]
    cmp ebp, 64
    jbe .Lbuffers
    mov esi, ebp
    shl esi, 6
    mov r15, rsi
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
    mov r12, rax
.Lbuffers:
    imul ebx, ebp, 40
    lea r13, [r12+rbx]
    mov rsi, r12
    mov edx, ebx
    call .Lread_all
    mov [rsp+64], r12
    mov [rsp+72], r13
    mov [rsp+80], ebp
    mov eax, [rsp+4]
    mov [rsp+84], eax
    lea rdi, [rsp+64]
    call table_dynamic_ops
    mov eax, eax
    mov [rsp+56], rax
    mov [rsp+48], rbp
    xor eax, eax
    xor edx, edx
    cmp qword ptr [rsp+56], 0
    jne .Lsave_digest
    movabs r8, 0x9e3779b185ebca87
    mov rsi, r13
    mov ecx, ebp
.Ldigest:
    test ecx, ecx
    jz .Lsave_digest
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
    jmp .Ldigest
.Lsave_digest:
    mov [rsp+32], rax
    mov [rsp+40], rdx
    jmp .Loutput
.Llife:
    lea rdi, [rsp+4]
    lea rsi, [rsp+32]
    mov qword ptr [rsp+32], 0
    mov qword ptr [rsp+40], 0
    mov qword ptr [rsp+48], 0
    call table_lifetime_reclaim
    mov eax, eax
    mov [rsp+56], rax
.Loutput:
    lea rsi, [rsp+32]
    mov edx, 32
    call .Lwrite_all
    cmp dword ptr [rsp], 0
    jne .Lok
    cmp dword ptr [rsp+12], 1
    jne .Lok
    cmp qword ptr [rsp+56], 0
    jne .Lok
    mov rsi, r13
    imul edx, ebp, 24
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
.Lread_all:
    xor edi, edi
    xor r8d, r8d
    jmp .Lio
.Lwrite_all:
    mov edi, [rsp+104]
    mov r8d, 1
.Lio:
    test edx, edx
    jz .Lio_done
    mov eax, r8d
    syscall
    cmp rax, -4                 # EINTR
    je .Lio
    test rax, rax
    jle .Lbad
    add rsi, rax
    sub rdx, rax
    jmp .Lio
.Lio_done:
    ret
.section .note.GNU-stack,"",@progbits
